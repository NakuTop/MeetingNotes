import Foundation
import Observation

@MainActor @Observable
final class VoiceLearningModel: Identifiable {
    let id = UUID()
    let playback: VoiceReviewModel
    private let repository: MeetingRepository
    private let library: LocalVoiceprintLibrary
    private let reader: VoiceprintClipReader
    private let settings: AppSettingsStore
    private let preferred: UUID?
    @ObservationIgnored private(set) var job: Task<Void,Never>?
    private var epoch = UUID()
    private var revision = UUID()
    private var versions: [UUID: Int] = [:]
    private(set) var crossMeeting = false
    private(set) var automatic: [VoiceAnswerCard] = []
    private(set) var comparisons: [VoiceAnswerCard] = []
    private var checks: [VoiceSupplementCheck] = []
    private var batchOptions: [VoiceAnswerCard] = []
    private var batchDigests: [UUID: Data] = [:]
    private(set) var target: UUID?
    private(set) var cards: [VoiceAnswerCard] = []
    private(set) var profiles: [VoiceprintProfileSummary] = []
    private(set) var busy = false
    private(set) var saving = false
    private(set) var progress = 0
    private(set) var total = 0
    private(set) var notice: String?
    private(set) var canUndo: UUID?
    var manualOffer: ManualVoiceOffer?
    private(set) var recovery: VoiceClipRecovery?
    var recoveryOpen = false
    private var markAfterSaving = false
    private var selectedProfile: VoiceprintProfileSummary? {
        if !creating { return person }
        return profiles.first { $0.name.localizedCaseInsensitiveCompare(answer) == .orderedSame }
    }
    private var oneTimeConsent = false
    var consent: Bool {
        get { settings.rememberVoices ?? oneTimeConsent }
        set { oneTimeConsent = newValue }
    }
    var wholeGroup = false
    var scope: String { wholeGroup ? "整组" : "这段" }
    var chosen: UUID?
    var newName = ""
    var creating = false
    var enabled: Bool { settings.localVoiceprintsEnabled }
    var current: VoiceAnswerCard? { cards.first }
    var heard: Bool { current.map { playback.heard.contains($0.id) } ?? false }
    var check: VoiceSupplementCheck? { current == nil ? checks.first : nil }
    var comparison: VoiceAnswerCard? { current == nil ? check?.disputed ?? comparisons.first : nil }
    var canSubmitBatch: Bool { checks.isEmpty && !automatic.isEmpty }
    var title: String {
        if crossMeeting { return "跨会议补样" }
        if current != nil { return "这是谁？" }
        if !automatic.isEmpty || comparison != nil { return "补充声纹" }
        return "说话人核对"
    }

    func references(for person: VoiceprintProfileSummary, card: VoiceAnswerCard) -> [VoiceSampleInfo] {
        guard let meeting = playback.sourceMeeting(card.question.source) else { return [] }
        let live = VoiceEnvironment.references(for: person, excluding: meeting.id,
            available: Set(playback.meetings.map(\.key)), track: card.question.source.track)
        let stored = person.originals.filter { clip in
            clip.source?.meetingKey != meeting.key && !live.contains { $0.source == clip.source }
        }
        return live + stored
    }

    var reference: VoiceSampleInfo? {
        guard let card = comparison, let p = profiles.first(where: { $0.name == card.question.label }) else { return nil }
        return references(for: p, card: card).first
    }

    var compared: Bool {
        if let check { return playback.heard.contains(check.disputed.id) }
        guard let card = comparison, let ref = reference else { return false }
        return playback.heard.contains(card.id) && playback.heard.contains(ref.id)
    }

    func comparisonTime(_ source: VoiceSampleSource) -> String {
        let date = playback.sourceMeeting(source)?.startedAt.formatted(.dateTime.month().day().hour().minute()) ?? ""
        let track = source.track == .master ? "主音轨" : source.track == .microphone ? "麦克风" : "远端"
        return "\(date) · \(track) · \(MeetingDisplayFormat.timecode(Double(source.startMS) / 1000))"
    }

    private func clearCards() {
        cards = []
        comparisons = []
        automatic = []
        checks = []
        batchOptions = []
        batchDigests = [:]
    }

    var person: VoiceprintProfileSummary? { profiles.first { $0.id == chosen } }
    var answer: String { creating ? newName.trimmingCharacters(in: .whitespacesAndNewlines) : person?.name ?? "" }

    init(repository: MeetingRepository, library: LocalVoiceprintLibrary, reader: VoiceprintClipReader,
         settings: AppSettingsStore, preferred: UUID?) {
        self.repository = repository
        self.library = library
        self.reader = reader
        self.settings = settings
        self.preferred = preferred
        playback = VoiceReviewModel(repository: repository, library: library, reader: reader)
    }

    func prepare(across: Bool = false) {
        playback.prepare(profiles: [])
        let list = playback.meetings
        target = list.first(where: { $0.id == preferred })?.id ?? list.first?.id
        if let target { load(target, across: across) } else { notice = "没有可回听的已结束会议。" }
    }

    func cancel() {
        epoch = UUID()
        job?.cancel()
        job = nil
        busy = false
        saving = false
        playback.reset()
        clearAnswer()
        clearCards()
        versions = [:]
        total = 0
        progress = 0
    }

    private func clearAnswer() {
        recovery?.cancel()
        recovery = nil
        playback.stop()
        manualOffer = nil
        chosen = nil
        wholeGroup = false
        newName = ""
        consent = false
        creating = false
    }

    private func checkedMeeting(_ id: UUID) throws -> MeetingRecord {
        guard enabled, crossMeeting || target == id else { throw VoiceprintError.staleOperation }
        let meeting = try repository.meeting(id: id)
        guard meeting.endedAt != nil, !meeting.state.blocksCaptureSettingsChanges,
              meeting.contentRevision == versions[id] else { throw VoiceprintError.staleOperation }
        return meeting
    }

    func load(_ id: UUID, includeDeferred: Bool = false, deep: Bool = false, across: Bool = false) {
        guard !saving else { return }
        cancel()
        let stamp = epoch
        target = id
        crossMeeting = across
        progress = 0
        total = 0
        busy = true
        notice = nil
        job = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == stamp { busy = false; job = nil } }
            do {
                let token = await library.currentRevision()
                let known = try await library.summaries()
                try Task.checkCancellation()
                guard enabled, stamp == epoch else { return }
                profiles = known
                revision = token
                let ids = across ? Array(playback.meetings.prefix(12).map(\.id)) : [id]
                var batches = [[VoiceQuestion]]()
                let enrolled = Set(known.map(\.name))
                for mid in ids {
                    try Task.checkCancellation()
                    let record = try repository.meeting(id: mid)
                    let names = record.speakerDisplayNames
                    if across && !names.values.contains(where: enrolled.contains) { continue }
                    versions[mid] = record.contentRevision
                    let meeting = try checkedMeeting(mid)
                    let partial = VoiceEnvironment.partialNames(meeting)
                    let entries = TranscriptCorrectionResolver.resolve(transcripts: meeting.transcripts,
                                                                       corrections: meeting.transcriptCorrections)
                    let unsafe = Set(meeting.transcripts.compactMap { row -> UUID? in
                        guard row.isFinal, row.speakerID != nil, row.sourceEvidence != .possibleEcho,
                              row.attributionStatus == .attributed || row.attributionStatus == .manuallyAssigned,
                              row.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue
                        else { return row.id }
                        return nil
                    })
                    let online = meeting.mode == .online
                    let skipped = settings.skippedSpeakerKeys()
                    let planned = await Task.detached(priority: .utility) {
                        let groups = VoiceGroup.make(entries, excluding: unsafe, preserveAll: true, names: names).filter {
                            if let label = names[$0.id] { return enrolled.contains(label) }
                            return !across && partial[$0.id] == nil && !skipped.contains($0.skipKey(meeting: mid))
                        }
                        return VoiceLearning.plan(groups: groups, meeting: mid, online: online,
                                                  names: names, profiles: known)
                    }.value
                    try Task.checkCancellation()
                    guard epoch == stamp else { return }
                    let pending = planned.filter { q in
                        guard !settings.hasRejectedVoice(q.key), includeDeferred || !settings.questionHidden(q.groupKey)
                        else { return false }
                        guard across else { return true }
                        guard let person = known.first(where: { $0.name == q.label }) else { return false }
                        return !person.references(excluding: mid).isEmpty
                    }
                    let batch = VoiceLearning.rounds(pending, limit: deep ? 480 : 48, perSpeaker: deep ? 200 : 12)
                    if !batch.isEmpty { batches.append(batch) }
                }
                // Interleave meetings so a single long recording cannot exhaust the scan.
                var plan = [VoiceQuestion]()
                for i in 0..<(batches.map(\.count).max() ?? 0) {
                    for batch in batches where i < batch.count && plan.count < (across ? 96 : deep ? 480 : 48) {
                        plan.append(batch[i])
                    }
                }
                total = plan.count
                var result: [VoiceAnswerCard] = []
                var verified: [VoiceAnswerCard] = []
                var uncertain: [VoiceAnswerCard] = []
                var probes: [VoiceLearning.Probe] = []
                let scanReader = reader.forScan()
                for q in plan {
                    try Task.checkCancellation()
                    let s = q.source
                    do {
                        guard let origin = playback.sourceMeeting(s) else { continue }
                        let audio = try await scanReader.samples(meetingID: origin.id, start: Double(s.startMS)/1000,
                                                             end: Double(s.endMS)/1000, track: s.track)
                        if let obs = try await library.observe(samples: audio) {
                            var card = VoiceLearning.card(q,observation: obs,profiles: known)
                            if q.label == nil {
                                card.reviewHint = try await library.reviewHint(for: obs,source: s)
                                result.append(card)
                            } else if let person = known.first(where: { $0.name == q.label }) {
                                let outside = references(for: person, card: card)
                                var qualified = card.verified
                                if across || !outside.isEmpty {
                                    if qualified != nil, try await library.independentEvidence(obs, id: person.id, excluding: origin.id) {
                                        qualified?.independentOf = origin.id
                                    } else { qualified = nil }
                                }
                                let candidate = VoiceAnswerCard(question: q, suggestion: qualified == nil ? nil : person.id,
                                    alternatives: [], verified: qualified, rank: card.rank)
                                let digest = obs.audioDigest ?? VoiceprintQuality.digest(audio)
                                probes.append(.init(card: candidate, observation: obs, digest: digest))
                                if qualified != nil {
                                    verified.append(candidate)
                                } else if !outside.isEmpty {
                                    uncertain.append(.init(question: q, suggestion: nil,
                                        alternatives: [], verified: nil, rank: Float(obs.quality ?? 0)))
                                }
                            }
                        } else if known.isEmpty {
                            try VoiceprintQuality.validate(samples: audio)
                            result.append(.init(question: q,suggestion: nil,alternatives: [],verified: nil,rank: 0))
                        }
                    } catch VoiceprintError.multipleSpeakers {
                    } catch VoiceprintError.poorAudio {
                    }
                    try Task.checkCancellation()
                    progress += 1
                }
                let review = await Task.detached(priority: .utility) { [probes] in
                    VoiceLearning.supplementChecks(probes)
                }.value
                guard await library.currentRevision() == token else { throw VoiceprintError.staleOperation }
                try Task.checkCancellation()
                guard epoch == stamp, enabled else { return }
                for mid in versions.keys { _ = try checkedMeeting(mid) }
                cards = VoiceLearning.shortlist(result)
                checks = review
                let pending = Set(review.map { $0.disputed.question.groupKey })
                batchOptions = verified.filter { !pending.contains($0.question.groupKey) }
                for probe in probes where probe.card.verified != nil {
                    batchDigests[probe.card.id] = probe.digest
                }
                automatic = VoiceEnvironment.best(batchOptions)
                let ready = Set((automatic + review.map(\.disputed)).compactMap { $0.question.label })
                comparisons = VoiceLearning.shortlist(uncertain.filter { !ready.contains($0.question.label ?? "") })
                if cards.isEmpty && automatic.isEmpty && comparison == nil {
                    notice = across ? "最近 12 场没有可补充的跨会议片段。可先在其他会议确认姓名。"
                                    : "本场暂无需要确认的发言。可切换会议或查看稍后处理的发言。"
                }
            } catch {
                if stamp == epoch { notice = VoiceprintPanelModel.message(for: error) }
            }
        }
    }

    func skip(later: Bool) {
        guard !busy, let q = current?.question else { return }
        clearAnswer()
        if later {
            settings.deferVoiceQuestion(q.groupKey, until: Date().addingTimeInterval(86400))
            cards.removeAll { $0.question.groupKey == q.groupKey }
        } else {
            settings.rejectVoice(q.key)
            cards.removeFirst()
        }
        notice = later ? "这组发言已推迟一天。" : "已跳过这段。"
    }

    func listen(_ item: VoiceAnswerCard) {
        guard !busy, let target = playback.sourceMeeting(item.question.source)?.id,
              (try? checkedMeeting(target)) != nil else {
            notice = "会议已变化，请重新筛选。"
            return
        }
        playback.play(item.id, source: item.question.source)
    }

    private func work(_ body: @escaping @MainActor () async throws -> Void) {
        guard !busy, enabled else { return }
        playback.stop()
        let stamp = epoch
        saving = true
        busy = true
        notice = nil
        job = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == stamp { saving = false; busy = false; job = nil } }
            do {
                try Task.checkCancellation()
                try await body()
            } catch let offer as ManualVoiceOffer {
                if epoch == stamp { manualOffer = offer }
            } catch {
                if epoch == stamp { notice = VoiceprintPanelModel.message(for: error) }
            }
        }
    }

    private func recorded(_ token: UUID, message: String) async throws {
        canUndo = token
        revision = token
        clearCards()
        clearAnswer()
        profiles = try await library.summaries()
        notice = message
    }

    func alternates(for card: VoiceAnswerCard) -> [VoiceAnswerCard] {
        guard canSubmitBatch, automatic.contains(where: { $0.id == card.id }),
              let person = card.verified?.observation.direct?.profileID else { return [] }
        let others = automatic.filter { $0.id != card.id }
        return batchOptions.filter { option in
            guard option.id != card.id, option.verified?.observation.direct?.profileID == person,
                  option.question.groupKey == card.question.groupKey else { return false }
            return VoiceEnvironment.best(others + [option]).count == automatic.count
        }
    }

    func replace(_ card: VoiceAnswerCard, with other: VoiceAnswerCard) {
        guard !busy, let index = automatic.firstIndex(where: { $0.id == card.id }),
              let valid = alternates(for: card).first(where: { $0.id == other.id }) else { return }
        playback.stop()
        automatic[index] = valid
        notice = nil
    }

    private func checkedAudio(_ q: VoiceQuestion, digest: Data?) async throws -> [Float] {
        let id = try checkedLabel(q)
        let s = q.source
        let audio = try await reader.samples(meetingID: id, start: Double(s.startMS)/1000,
                                             end: Double(s.endMS)/1000, track: s.track)
        try Task.checkCancellation()
        if let digest, VoiceprintQuality.digest(audio) != digest { throw VoiceprintError.staleOperation }
        _ = try checkedLabel(q)
        guard consent else { throw VoiceprintError.consentRequired }
        return audio
    }

    func addAutomatic() {
        guard consent, canSubmitBatch else { return }
        let selected = automatic
        work {
            var audio = [[Float]]()
            for card in selected {
                guard let digest = self.batchDigests[card.id] else { throw VoiceprintError.staleOperation }
                let samples = try await self.checkedAudio(card.question, digest: digest)
                if self.settings.rememberVoices == true { audio.append(samples) }
            }
            for card in selected { _ = try self.checkedLabel(card.question) }
            guard self.consent else { throw VoiceprintError.consentRequired }
            let token = try await self.library.addVerified(selected.compactMap(\.verified), consent: true, audio: audio)
            try await self.recorded(token,message: "已补充 \(selected.count) 段，未改转录。可撤销本批，或继续筛选。")
        }
    }

    private func checkedLabel(_ q: VoiceQuestion) throws -> UUID {
        guard let mid = playback.sourceMeeting(q.source)?.id, let label = q.label else {
            throw VoiceprintError.staleOperation
        }
        let meeting = try checkedMeeting(mid)
        let ids = Set(q.turn.transcriptIDs)
        let rows = meeting.transcripts.filter { ids.contains($0.id) }
        guard !ids.isEmpty, rows.count == ids.count, meeting.speakerDisplayNames[q.speaker] == label,
              rows.allSatisfy({ $0.isFinal && $0.speakerID == q.speaker && $0.sourceEvidence != .possibleEcho &&
                ($0.attributionStatus == .attributed || $0.attributionStatus == .manuallyAssigned) &&
                $0.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue })
        else { throw VoiceprintError.staleOperation }
        return mid
    }

    func skipComparison() {
        guard !busy, let card = comparison else { return }
        if let check {
            guard (try? checkedLabel(card.question)) != nil else {
                notice = "会议已变化，请重新筛选。"
                return
            }
            clearAnswer()
            settings.rejectVoice(card.question.key)
            checks.removeFirst()
            batchOptions += check.retained
            if let replacement = check.replacement { batchOptions.append(replacement) }
            automatic = VoiceEnvironment.best(batchOptions)
            notice = check.replacement == nil ? "已保留另两段候选，声纹未修改。" : "已换掉这一段，另两段候选已保留。"
            return
        }
        clearAnswer()
        settings.rejectVoice(card.question.key)
        comparisons.removeFirst()
        notice = "已跳过这段，姓名和声纹均未修改。"
    }

    func saveComparison() {
        guard let item = comparison, compared, consent,
              let p = profiles.first(where: { $0.name == item.question.label }) else { return }
        let q = item.question
        let expected = check?.digest
        markAfterSaving = false
        work {
            let audio = try await self.checkedAudio(q, digest: expected)
            let token = try await self.library.learn(name: p.name, samples: audio, consent: true, source: q.source,
                addingTo: p.id, expecting: self.revision, offerManual: true)
            try await self.recorded(token, message: "已补充「\(p.name)」的声纹，原转录未修改。")
        }
    }

    func keepManual(_ offer: ManualVoiceOffer) {
        if let card = comparison {
            guard compared, consent, card.question.source == offer.source, card.question.label == offer.name else { return }
            let expected = check?.digest
            manualOffer = nil
            work {
                _ = try await self.checkedAudio(card.question, digest: expected)
                let change = try await self.library.keepForReview(offer, consent: true)
                try await self.recorded(change, message: "已保存手动样本，仅用于回听提示。")
            }
            return
        }
        guard consent, let target, let q = current?.question, q.source == offer.source,
              selectedProfile?.id == offer.profile,
              answer.localizedCaseInsensitiveCompare(offer.name) == .orderedSame else { return }
        let mark = markAfterSaving
        manualOffer = nil
        work {
            _ = try self.checkedMeeting(target)
            let token = try await self.library.keepForReview(offer,consent: true)
            try await self.finishAnswer(token, name: offer.name, target: target, question: q,
                                        mark: mark, manual: true)
        }
    }

    func closeRecovery() {
        guard let recovery else { return }
        recovery.cancel()
        guard let token = recovery.saved else { return }
        work { try await self.recorded(token, message: recovery.notice ?? "声纹已保存。") }
    }

    func addOne(confirmed: Bool = false, mark: Bool = false) {
        guard consent, heard || confirmed, let target, let q = current?.question, !answer.isEmpty else { return }
        let name = selectedProfile?.name ?? answer
        let profile = selectedProfile?.id
        markAfterSaving = mark
        let expected = revision
        work {
            _ = try self.checkedMeeting(target)
            let s = q.source
            do {
                let audio = try await self.reader.samples(meetingID: target, start: Double(s.startMS)/1000,
                                                           end: Double(s.endMS)/1000, track: s.track)
                try Task.checkCancellation()
                _ = try self.checkedMeeting(target)
                let token = try await self.library.learn(name: name,samples: audio,consent: true,source: s,
                                                          addingTo: profile,expecting: expected,offerManual: true)
                try await self.finishAnswer(token, name: name, target: target, question: q, mark: mark, manual: false)
            } catch let reason as VoiceprintError where reason == .multipleSpeakers || reason == .poorAudio {
                try Task.checkCancellation()
                _ = try self.checkedMeeting(target)
                if mark { try self.assign(name, target: target, question: q) }
                self.notice = (mark ? "已将\(self.scope)标注为「\(name)」。" : "转录未改动。") + VoiceprintPanelModel.audioNotice(reason)
                self.clearAnswer()
                self.clearCards()
                self.recovery = VoiceClipRecovery(name: name, meeting: target, original: s,
                    library: self.library, reader: self.reader, settings: self.settings, playback: self.playback)
            }
        }
    }

    func undo() {
        guard let token = canUndo else { return }
        work {
            try await self.library.undoLearning(token)
            self.canUndo = nil
            self.clearCards()
            self.clearAnswer()
            self.profiles = try await self.library.summaries()
            self.notice = "已撤销上次声纹更新。"
        }
    }

    private func finishAnswer(_ token: UUID, name: String, target: UUID, question: VoiceQuestion,
                              mark: Bool, manual: Bool) async throws {
        let saved = manual ? "已保存手动样本，仅用于回听提示。" : "已记住声音。"
        var status = "转录未改动。"
        if mark {
            do {
                try assign(name, target: target, question: question)
                status = "已标注\(scope)发言。"
            } catch {
                status = "未能标注姓名，请在转录中核对。"
            }
        }
        try await recorded(token, message: saved + status)
    }

    // A suggestion or automatic addition never calls this method.
    private func assign(_ name: String, target: UUID, question q: VoiceQuestion) throws {
        let meeting = try checkedMeeting(target)
        let ids = Set(q.turn.transcriptIDs)
        let records = meeting.transcripts.filter { ids.contains($0.id) }
        guard !ids.isEmpty, records.count == ids.count,
              records.allSatisfy({ $0.speakerID == q.speaker && $0.isFinal && $0.attributionStatus == .attributed })
        else { throw VoiceprintError.staleOperation }
        guard q.label == nil, meeting.speakerDisplayNames[q.speaker] == nil else {
            throw VoiceprintError.staleOperation
        }
        if wholeGroup {
            guard q.groupCount > ids.count, !crossMeeting else { throw VoiceprintError.staleOperation }
            try repository.setSpeakerDisplayName(meetingID: target, speakerID: q.speaker, displayName: name)
            settings.rememberSpeakerName(name)
            return
        }
        let existing = MeetingSpeakerIdentities(meeting: meeting).id(forName: name)
        _ = try repository.assignSpeaker(meetingID: target, transcriptIDs: q.turn.transcriptIDs,
                                         speakerID: existing, createNew: existing == nil,
                                         displayName: existing == nil ? name : nil)
    }

    func labelOnly(confirmed: Bool = false) {
        guard !busy, heard || confirmed, let target, let q = current?.question, !answer.isEmpty else { return }
        do {
            try assign(answer, target: target, question: q)
            notice = "已将\(scope)标为「\(answer)」，未补充声纹。"
            clearAnswer()
            clearCards()
        } catch { notice = VoiceprintPanelModel.message(for: error) }
    }
}
