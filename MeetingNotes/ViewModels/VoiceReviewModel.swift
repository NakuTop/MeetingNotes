import AVFoundation
import Foundation
import Observation

@MainActor @Observable
final class VoiceReviewModel {
    private let repository: MeetingRepository
    private let library: LocalVoiceprintLibrary
    private let reader: VoiceprintClipReader
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var playback: Task<Void,Never>?
    @ObservationIgnored private(set) var scan: Task<Void,Never>?
    private(set) var meetings: [VoiceReviewMeeting] = []
    private(set) var playing: UUID?
    private(set) var heard = Set<UUID>()
    private(set) var clips: [VoiceReviewClip] = []
    private(set) var decisions: [UUID:VoiceJudgment] = [:]
    private(set) var eligible: Set<UUID> = []
    private(set) var scanned = 0
    private(set) var total = 0
    private(set) var running = false
    private(set) var notice: String?
    private(set) var playbackNotice: String?
    var target: UUID?
    var extended = true
    var stats: VoiceReviewStats { VoiceReviewStats(clips, decisions: decisions) }

    init(repository: MeetingRepository, library: LocalVoiceprintLibrary, reader: VoiceprintClipReader) {
        self.repository = repository
        self.library = library
        self.reader = reader
    }

    func prepare(profiles: [VoiceprintProfileSummary]) {
        reset()
        do {
            meetings = try repository.meetings().filter { $0.endedAt != nil && !$0.audioRemoved && !$0.state.blocksCaptureSettingsChanges }
                .map { .init(id: $0.id, startedAt: $0.startedAt, title: $0.title) }
                .sorted { $0.startedAt > $1.startedAt }
            let sources = Set(profiles.flatMap(\.samples).compactMap { $0.source?.meetingKey })
            target = meetings.first { !sources.contains($0.key) }?.id ?? meetings.first?.id
        } catch {
            meetings = []
            target = nil
            notice = "未能载入会议列表。"
        }
    }

    func sourceMeeting(_ source: VoiceSampleSource?) -> VoiceReviewMeeting? {
        guard let source else { return nil }
        return meetings.first { $0.key == source.meetingKey }
    }

    func stop() {
        playback?.cancel()
        playback = nil
        player?.stop()
        player = nil
        playing = nil
        playbackNotice = nil
    }

    func play(_ id: UUID, source: VoiceSampleSource) {
        let current = playing == id
        stop()
        guard !current else { return }
        let record = sourceMeeting(source)
        playing = id
        playback = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.player = nil; self.playing = nil; self.playback = nil } }
            do {
                let samples: [Float]
                if let saved = try await library.originalAudio(id, source: source) {
                    samples = saved
                } else if let record {
                    samples = try await reader.samples(meetingID: record.id, start: Double(source.startMS)/1000,
                        end: Double(source.endMS)/1000, track: source.track)
                } else { throw VoiceprintError.poorAudio }
                try Task.checkCancellation()
                // PCM encoding only. The clip stays in memory throughout playback.
                let data = try await Self.playbackData(samples)
                try Task.checkCancellation()
                let audio = try AVAudioPlayer(data: data)
                player = audio
                guard audio.play() else { throw VoiceprintError.poorAudio }
                try await Task.sleep(for: .seconds(min(1.0,audio.duration)))
                try Task.checkCancellation()
                if audio.currentTime > 0.5 { heard.insert(id) }
                try await Task.sleep(for: .seconds(max(0,audio.duration - 1.0) + 0.1))
            } catch {
                if !Task.isCancelled { playbackNotice = "无法回听，请检查原会议录音是否仍可用。" }
            }
        }
    }

    nonisolated static func playbackData(_ samples: [Float]) async throws -> Data {
        try Task.checkCancellation()
        let bytes = BailianASR.wav(samples)
        try Task.checkCancellation()
        return bytes
    }

    func judge(_ id: UUID, as answer: VoiceJudgment?) {
        guard !running, clips.contains(where: { $0.id == id }) else { return }
        if case .known(let person) = answer, !eligible.contains(person) { return }
        decisions[id] = answer
    }

    func reset() {
        stop()
        scan?.cancel()
        scan = nil
        clips = []
        decisions = [:]
        heard.removeAll()
        eligible = []
        running = false
        total = 0
        scanned = 0
        notice = nil
    }

    func start() {
        guard let id = target, !running else { return }
        reset()
        running = true
        scan = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.running = false; self.scan = nil } }
            do {
                let revision = await library.currentRevision()
                let known = try await library.auditReferenceIDs(excluding: id)
                try Task.checkCancellation()
                guard !known.isEmpty else {
                    notice = "没有来自其他会议的可用样本。请换一场会议，或先为旧样本补全来源。"
                    return
                }
                eligible = known
                let meeting = try repository.meeting(id: id)
                guard meeting.endedAt != nil, !meeting.state.blocksCaptureSettingsChanges else { throw VoiceprintError.staleOperation }
                let version = meeting.contentRevision
                let entries = TranscriptCorrectionResolver.resolve(transcripts: meeting.transcripts,
                                                                   corrections: meeting.transcriptCorrections)
                let unsafe = Set(meeting.transcripts.compactMap { row -> UUID? in
                    guard row.isFinal, row.speakerID != nil, row.sourceEvidence != .possibleEcho,
                          row.attributionStatus == .attributed || row.attributionStatus == .manuallyAssigned,
                          row.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue else { return row.id }
                    return nil
                })
                let online = meeting.mode == .online
                let expanded = extended
                let planned = await Task.detached(priority: .utility) {
                    VoiceReviewPlan.clips(meeting: id, entries: entries, unsafe: unsafe, online: online, extended: expanded)
                }.value
                try Task.checkCancellation()
                total = planned.count
                var results: [VoiceReviewClip] = []
                var trials: [VoiceTrial] = []
                let scanReader = reader.forScan()
                for var clip in planned {
                    try Task.checkCancellation()
                    let s = clip.source
                    do {
                        let audio = try await scanReader.samples(meetingID: id, start: Double(s.startMS)/1000,
                                                             end: Double(s.endMS)/1000, track: s.track)
                        if let observation = try await library.observe(samples: audio, excludingMeeting: id) {
                            clip.prediction = observation.direct?.profileID
                            clip.alternatives = observation.reviewAlternatives
                            trials.append(.init(id: clip.id, group: clip.group, source: s, observation: observation))
                        }
                        results.append(clip)
                    } catch VoiceprintError.poorAudio {
                    } catch VoiceprintError.multipleSpeakers {
                    }
                    try Task.checkCancellation()
                    guard await library.currentRevision() == revision else { throw VoiceprintError.staleOperation }
                    try Task.checkCancellation()
                    scanned += 1
                }
                guard try repository.meeting(id: id).contentRevision == version, target == id else {
                    throw VoiceprintError.staleOperation
                }
                let additions = VoiceConsensus.additions(trials)
                for i in results.indices {
                    guard let extra = additions[results[i].id] else { continue }
                    results[i].prediction = extra.profileID
                    results[i].groupSupported = true
                }
                clips = results.sorted { $0.source.startMS < $1.source.startMS }
                if results.isEmpty { notice = "没有符合要求的单人发言，试试另一场会议。" }
            } catch VoiceprintError.staleOperation {
                if !Task.isCancelled { notice = "会议或声纹已更新。请重新核对。" }
            } catch {
                if !Task.isCancelled { notice = "核对未完成，请检查录音和本机模型。" }
            }
        }
    }
}
