import Foundation
import SwiftData

struct VoiceImpact: Sendable {
    let meeting: UUID
    let contentRevision: Int
    let libraryRevision: UUID
    let sampleCount: Int
    let clipCount: Int
    let withoutVoice: [String]
    let withoutRecording: [String]
    let losesIdentity: [String]
    let remainingVoices: [String]
    let missingSources: Int
    let blocked: [String]
    let available: Bool
}

struct OriginalCandidate: Sendable {
    let person: UUID
    let name: String
    let source: VoiceSampleSource
}

@MainActor
final class VoicePreservation {
    let library: LocalVoiceprintLibrary
    let reader: VoiceprintClipReader
    let settings: AppSettingsStore

    init(library: LocalVoiceprintLibrary, reader: VoiceprintClipReader, settings: AppSettingsStore) {
        self.library = library
        self.reader = reader
        self.settings = settings
    }

    var allowed: Bool { settings.rememberVoices == true && settings.localVoiceprintsEnabled }

    func inspect(_ meeting: MeetingRecord) async throws -> VoiceImpact {
        let token = await library.currentRevision()
        let profiles = try await library.summaries()
        guard token == (await library.currentRevision()) else { throw VoiceprintError.staleOperation }
        let key = ProjectHash.key("voice-source", meeting.id.uuidString)
        let ids = Set(meeting.transcripts.lazy.filter(\.isFinal).compactMap(\.speakerID))
        let labels = Set(meeting.speakerDisplayNames.filter { ids.contains($0.key) }.values)
        let samples = profiles.flatMap(\.samples).filter { $0.source?.meetingKey == key }
        let clips = profiles.flatMap(\.originals).filter { $0.source?.meetingKey == key }
        let known = Set(profiles.map(\.name))
        let hasAudio = Set(profiles.filter { !$0.originals.isEmpty }.map(\.name))
        let loses = profiles.filter { p in
            let regular = p.samples.filter { !$0.manual }
            return !regular.isEmpty && regular.allSatisfy { $0.source?.meetingKey == key }
        }
        // Source-less legacy records must never be silently attributed to this meeting.
        let related = profiles.filter { person in
            labels.contains(person.name) || (person.samples + person.originals).contains { $0.source?.meetingKey == key }
        }
        let others = related.filter { person in
            person.samples.contains { !$0.manual && $0.source?.meetingKey != key }
        }
        let missing = related.flatMap(\.samples).filter { $0.source == nil }.count
        let blocked = loses.filter { person in
            person.originals.contains { $0.source?.meetingKey != key } ||
                person.samples.contains { $0.manual && $0.source?.meetingKey != key }
        }
        return .init(meeting: meeting.id, contentRevision: meeting.contentRevision, libraryRevision: token,
                     sampleCount: samples.count, clipCount: clips.count, withoutVoice: labels.subtracting(known).sorted(),
                     withoutRecording: labels.intersection(known).subtracting(hasAudio).sorted(),
                     losesIdentity: loses.map(\.name).sorted(), remainingVoices: others.map(\.name).sorted(),
                     missingSources: missing, blocked: blocked.map(\.name).sorted(),
                     available: !labels.isDisjoint(with: known))
    }

    // Only real attributed rows can supply audio. Inferred turns, overlapping
    // speakers, manual overrides of overlap, and echo are hard boundaries.
    static func candidates(_ meeting: MeetingRecord, profiles: [VoiceprintProfileSummary]) -> [OriginalCandidate] {
        let labels = meeting.speakerDisplayNames
        let usable = profiles.filter { profile in
            labels.values.contains(profile.name) && profiles.filter { $0.name == profile.name }.count == 1
        }
        guard !usable.isEmpty else { return [] }
        let rows = meeting.transcripts.filter(\.isFinal)
        let unsafe = Set(rows.compactMap { row -> UUID? in
            guard row.speakerID != nil, row.sourceEvidence != .possibleEcho,
                  row.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue,
                  row.attributionStatus == .attributed || row.attributionStatus == .manuallyAssigned else { return row.id }
            return nil
        })
        let entries = TranscriptCorrectionResolver.resolve(transcripts: rows, corrections: meeting.transcriptCorrections)
        let groups = VoiceGroup.make(entries, excluding: unsafe, preserveAll: true, names: labels)
        let saved = profiles.flatMap(\.originals).compactMap(\.source)
        let key = ProjectHash.key("voice-source", meeting.id.uuidString)
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var queues = [[OriginalCandidate]]()
        for group in groups {
            guard let name = labels[group.id], let person = usable.first(where: { $0.name == name }) else { continue }
            var sources = [VoiceSampleSource]()
            // Give the exact spans previously enrolled by the user first choice.
            let registered = person.samples.filter { !$0.manual && $0.enhanced }.compactMap(\.source)
            for s in registered where s.meetingKey == key && s.startMS >= 0 && s.endMS > s.startMS &&
                (5000...20000).contains(s.endMS - s.startMS) {
                let start = Double(s.startMS)/1000, end = Double(s.endMS)/1000
                let hits = rows.filter { $0.endTime > start + 0.03 && $0.startTime < end - 0.03 }
                    .sorted { $0.startTime < $1.startTime }
                var cursor = start
                let valid = !hits.isEmpty && hits.allSatisfy { row in
                    guard let raw = row.speakerID, labels[raw] == name, !unsafe.contains(row.id),
                          MeetingDetailViewModel.voiceTrack(for: row.source, meeting: meeting) == s.track,
                          row.startTime <= cursor + 0.45, row.startTime >= cursor - 0.08 || cursor == start else { return false }
                    cursor = row.endTime
                    return true
                }
                if valid && cursor >= end - 0.15 { sources.append(s) }
            }
            let windows = group.windows
            var ordered = Array(windows.prefix(5))
            let sorted = windows.sorted { $0.startTime < $1.startTime }
            let number = min(12, sorted.count)
            for i in 0..<number { ordered.append(sorted[i * sorted.count / number]) }
            for turn in ordered where turn.transcriptIDs.allSatisfy({ id in
                guard let row = byID[id], let raw = row.speakerID else { return false }
                return !unsafe.contains(id) && raw == turn.speakerID && labels[raw] == name && row.source == turn.source
            }) {
                sources.append(.init(meetingID: meeting.id, track: MeetingDetailViewModel.voiceTrack(for: turn.source, meeting: meeting),
                                     start: turn.startTime, end: turn.endTime))
            }
            var queue = [OriginalCandidate]()
            for s in sources where !saved.contains(where: { $0.overlaps(s) }) && !queue.contains(where: { $0.source.overlaps(s) }) {
                queue.append(.init(person: person.id, name: name, source: s))
                if queue.count == 12 { break }
            }
            queues.append(queue)
        }
        return Array((0..<12).flatMap { index in queues.compactMap { $0.indices.contains(index) ? $0[index] : nil } }.prefix(72))
    }

    func collect(_ meeting: MeetingRecord, progress: (Int, Int) -> Void = { _,_ in }) async throws -> Int {
        guard allowed else { throw VoiceprintError.consentRequired }
        let version = meeting.contentRevision, id = meeting.id
        let known = try await library.summaries()
        func validate() throws {
            try Task.checkCancellation()
            guard allowed, !meeting.isDeleted, meeting.id == id, meeting.contentRevision == version, meeting.endedAt != nil,
                  !meeting.audioRemoved, !meeting.state.blocksCaptureSettingsChanges else { throw VoiceprintError.staleOperation }
        }
        try validate()
        let choices = Self.candidates(meeting, profiles: known)
        progress(0, choices.count)
        let scan = reader.forScan()
        var added = 0
        for (index, candidate) in choices.enumerated() {
            try validate()
            defer { progress(index + 1, choices.count) }
            let s = candidate.source
            let audio: [Float]
            do {
                audio = try await scan.samples(meetingID: id, start: Double(s.startMS)/1000,
                                               end: Double(s.endMS)/1000, track: s.track)
            } catch is CancellationError { throw CancellationError() }
            catch VoiceprintError.poorAudio { continue }
            do {
                guard let observed = try await library.observe(samples: audio) else { continue }
                try validate()
                if try await library.keepConfirmed(audio, source: s, name: candidate.name,
                    owner: candidate.person, observation: observed, consent: allowed) { added += 1 }
            } catch VoiceprintError.poorAudio { continue }
            catch VoiceprintError.multipleSpeakers { continue }
        }
        return added
    }
}

extension VoicePreservation {
    func upgradeIfNeeded() async {
        guard allowed else { return }
        do {
            _ = try await library.rebuildOriginals(onlyOutdated: true)
        } catch {
            // The last complete set stays available. The management sheet
            // exposes an explicit retry, including a diagnostic on failure.
        }
    }
}
