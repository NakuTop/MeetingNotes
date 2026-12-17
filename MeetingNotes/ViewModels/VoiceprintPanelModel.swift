import Foundation
import Observation

struct VoiceprintSelection: Sendable {
    let meetingID: UUID
    let start: Double
    let end: Double
    let canEnroll: Bool
    var canMatch = true
    var canListen = true
    var track: AudioTrack = .master
}

@MainActor @Observable
final class VoiceprintPanelModel: Identifiable {
    let id = UUID()
    let selection: VoiceprintSelection?
    let audit: VoiceReviewModel?
    let learning: VoiceLearningModel?
    private let library: LocalVoiceprintLibrary
    private let reader: VoiceprintClipReader
    private let settings: AppSettingsStore
    private let onConfirmName: @MainActor (String) -> Bool
    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    private var configurationTask: Task<Void, Never>?
    private static var configurationRevision: UInt64 = 0
    private var token = UUID()
    var manualOffer: ManualVoiceOffer?
    private var markAfterSaving = false
    private(set) var recovery: VoiceClipRecovery?
    var recoveryOpen = false
    var enrollmentName = "" {
        didSet {
            if oldValue != enrollmentName {
                manualOffer = nil
                enrollmentConsent = false
                recovery = nil
            }
        }
    }
    var trimmedName: String { enrollmentName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var oneTimeConsent = false
    var enrollmentConsent: Bool {
        get { settings.rememberVoices ?? oneTimeConsent }
        set { oneTimeConsent = newValue }
    }

    var rememberVoices: Bool {
        get { settings.rememberVoices == true }
        set {
            settings.rememberVoices = newValue
            if newValue && !enabled { setEnabled(true) }
            let prior = configurationTask
            let library = library
            configurationTask = Task {
                await prior?.value
                await library.setRetention(newValue)
            }
        }
    }
    var applyNameToGroup = false
    var groupLabel: String?
    var priorLabel: String?
    var originalName: String?
    var groupSize = 0
    var appliesToGroup: Bool { applyNameToGroup && nameGroup != nil }
    var scope: String { appliesToGroup ? "本组" : "本段" }
    private(set) var confirmedLabel: String?

    private func confirmLabel(_ name: String) -> Bool {
        let saved: Bool
        if applyNameToGroup {
            guard let nameGroup else { return false }
            saved = nameGroup(name)
        } else { saved = onConfirmName(name) }
        if saved {
            confirmedLabel = name
            suggestion = nil
        }
        return saved
    }
    var nameGroup: ((String) -> Bool)?
    private(set) var profiles: [VoiceprintProfileSummary] = []
    private(set) var suggestion: VoiceprintSuggestion?
    private(set) var isWorking = false
    private(set) var message: String?
    private(set) var undoToken: UUID?
    private var sampleSource: VoiceSampleSource? {
        guard let selection, selection.start >= 0, selection.start < 1e10,
              selection.end > selection.start, selection.end < 1e10 else { return nil }
        return VoiceSampleSource(meetingID: selection.meetingID, track: selection.track,
                                 start: selection.start, end: selection.end)
    }
    var previousOwner: String? {
        guard let source = sampleSource else { return nil }
        return profiles.first { profile in
            profile.samples.contains { $0.source?.sameClip(as: source) == true }
        }?.name
    }
    var enabled: Bool { settings.localVoiceprintsEnabled }

    init(library: LocalVoiceprintLibrary, reader: VoiceprintClipReader, settings: AppSettingsStore,
         repository: MeetingRepository? = nil, selection: VoiceprintSelection?, onConfirmName: @escaping @MainActor (String) -> Bool) {
        self.learning = repository.map {
            VoiceLearningModel(repository: $0, library: library, reader: reader, settings: settings,
                               preferred: selection?.meetingID)
        }
        self.audit = repository.map { VoiceReviewModel(repository: $0, library: library, reader: reader) }
        self.library = library
        self.reader = reader
        self.settings = settings
        self.selection = selection
        self.onConfirmName = onConfirmName
    }

    func load() {
        run { try await self.library.summaries() } apply: { self.profiles = $0 }
    }

    func setEnabled(_ value: Bool) {
        cancel()
        undoToken = nil
        settings.localVoiceprintsEnabled = value
        Self.configurationRevision += 1
        let revision = Self.configurationRevision
        let library = library
        // A bounded state update survives closing the sheet. Monotonic requests
        // prevent rapid toggles (including another window) arriving out of order.
        configurationTask = Task {
            await library.setEnabled(value, request: revision)
        }
        message = value ? "仅在本机处理；匹配结果必须由你确认。" : "已停用声纹匹配。已录入的声纹仍可删除。"
    }

    func labelOnly() {
        guard selection != nil, !isWorking, !trimmedName.isEmpty else { return }
        manualOffer = nil
        enrollmentConsent = false
        recovery = nil
        message = confirmLabel(trimmedName) ? "已将\(scope)标为「\(trimmedName)」，声纹库未改动。" :
            Self.message(for: SpeakerAssignmentError.staleTranscript)
    }

    func keepManual(_ offer: ManualVoiceOffer) {
        guard enabled, enrollmentConsent, selection?.canEnroll == true,
              offer.source == sampleSource, trimmedName.localizedCaseInsensitiveCompare(offer.name) == .orderedSame else { return }
        let mark = markAfterSaving
        manualOffer = nil
        run {
            let change = try await self.library.keepForReview(offer,consent: true)
            return (change,try await self.library.summaries())
        } apply: { change, profiles in
            self.profiles = profiles
            self.undoToken = change
            self.enrollmentConsent = false
            if mark {
                self.message = self.confirmLabel(offer.name) ? "已标注\(self.scope)，并保存手动样本。" :
                    "已保存手动样本。原转录已变化，请重新标注姓名。"
            } else {
                self.message = "已给\(offer.name)保存手动样本，仅用于回听提示。"
            }
        }
    }

    func enroll(voiceOnly: Bool = false) {
        guard enabled, enrollmentConsent, selection?.canEnroll == true else { return }
        let name = enrollmentName.trimmingCharacters(in: .whitespacesAndNewlines)
        markAfterSaving = false
        let existing = profiles.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        let apply = applyNameToGroup && !voiceOnly ? nameGroup : nil
        run(onAudioFailure: { reason in
            self.audioUnavailable(name: name, mark: false, reason: reason)
        }) {
            let samples = try await self.selectedSamples()
            let change = try await self.library.learn(name: name, samples: samples, consent: true, source: self.sampleSource,
                                                       addingTo: existing?.id, offerManual: true)
            try Task.checkCancellation()
            return (change, try await self.library.summaries())
        } apply: { change, profiles in
            self.undoToken = change
            self.profiles = profiles
            self.enrollmentConsent = false
            self.enrollmentName = ""
            if let apply {
                self.applyNameToGroup = false
                self.nameGroup = nil
                self.groupLabel = nil
                self.message = apply(name) ? "声纹已加密保存，已将本组标为\(name)。" : "声纹已保存。本组已变化，请重新确认姓名。"
            } else {
                self.message = "声纹已加密保存在本机；未修改任何转录姓名。"
            }
        }
    }

    func supplement(_ profile: VoiceprintProfileSummary) {
        guard enabled, enrollmentConsent, selection?.canEnroll == true else { return }
        markAfterSaving = false
        enrollmentName = profile.name
        enrollmentConsent = true
        run(onAudioFailure: { reason in
            self.audioUnavailable(name: profile.name, mark: false, reason: reason)
        }) {
            let samples = try await self.selectedSamples()
            let change = try await self.library.learn(name: profile.name, samples: samples, consent: true,
                                                     source: self.sampleSource, addingTo: profile.id, offerManual: true)
            return (change, try await self.library.summaries())
        } apply: { change, profiles in
            self.undoToken = change
            self.profiles = profiles
            self.enrollmentConsent = false
            if profiles.first(where: { $0.id == profile.id })?.sampleCount == profile.sampleCount {
                self.message = "已为原样本补全双模型声纹，未占用新名额。"
            } else {
                self.message = "已为\(profile.name)补充样本。原始样本已保留。"
            }
        }
    }

    private func audioUnavailable(name: String, mark: Bool, reason: VoiceprintError) {
        guard let selection, let source = sampleSource, enabled, enrollmentConsent else { return }
        enrollmentConsent = false
        if mark && !confirmLabel(name) {
            message = Self.message(for: SpeakerAssignmentError.staleTranscript)
            return
        }
        let result = mark ? "已标注为「\(name)」（\(scope)）。" : "转录未改动。"
        message = result + Self.audioNotice(reason)
        recovery = VoiceClipRecovery(name: name, meeting: selection.meetingID, original: source,
                                     library: library, reader: reader, settings: settings, playback: audit)
    }

    static func audioNotice(_ reason: VoiceprintError) -> String {
        reason == .multipleSpeakers ? "这段可能有多人讲话，未保存整段声纹。" : "这段人声不够清晰，未保存声纹。"
    }

    func closeRecovery() {
        guard let recovery else { return }
        recovery.cancel()
        guard let saved = recovery.saved else { return }
        let text = recovery.notice
        self.recovery = nil
        undoToken = saved
        run { try await self.library.summaries() } apply: {
            self.profiles = $0
            self.message = text
        }
    }

    func correctAndLearn(moving: Bool = false) {
        guard enabled, enrollmentConsent, selection?.canEnroll == true, let source = sampleSource else { return }
        markAfterSaving = true
        let existing = profiles.first { $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame }
        let name = existing?.name ?? trimmedName
        run(onAudioFailure: { reason in
            self.audioUnavailable(name: name, mark: true, reason: reason)
        }, onDuplicate: {
            self.enrollmentConsent = false
            self.message = self.confirmLabel(name) ? "已标注\(self.scope)。声纹样本重复，未再次录入。"
                : Self.message(for: SpeakerAssignmentError.staleTranscript)
        }) {
            let samples = try await self.selectedSamples()
            let change = try await self.library.learn(name: name, samples: samples, consent: true,
                                                      source: source, addingTo: existing?.id,
                                                      correcting: moving, offerManual: true)
            return (change, try await self.library.summaries())
        } apply: { change, profiles in
            self.profiles = profiles
            self.undoToken = change
            self.enrollmentConsent = false
            self.message = self.confirmLabel(name) ? "已标注\(self.scope)并更新本机声纹。"
                : "声纹已更新，转录已变化，未修改本段姓名。可撤销声纹更新。"
        }
    }

    func remove(_ sample: VoiceSampleInfo, from profile: VoiceprintProfileSummary) {
        run {
            let change = try await self.library.removeSample(profile: profile.id, sample: sample.id)
            return (change, try await self.library.summaries())
        } apply: { change, profiles in
            self.profiles = profiles
            self.undoToken = change
            self.message = "已移除这段声纹，原录音和转录未修改。"
        }
    }

    func undoLearning() {
        guard let undoToken else { return }
        run {
            try await self.library.undoLearning(undoToken)
            return try await self.library.summaries()
        } apply: { profiles in
            self.profiles = profiles
            self.undoToken = nil
            self.message = "已撤销上次声纹更新，转录姓名保持不变。"
        }
    }

    func match() {
        guard enabled, selection?.canMatch == true else { return }
        run {
            let samples = try await self.selectedSamples()
            return try await self.library.suggest(samples: samples)
        } apply: { suggestion in
            self.suggestion = suggestion
            self.message = suggestion == nil ? "没有足够明确的匹配；未更改任何说话人。" : nil
        }
    }

    func confirmSuggestion() {
        guard let suggestion else { return }
        run {
            try await self.library.confirmedName(for: suggestion)
        } apply: { name in
            self.message = self.confirmLabel(name)
                ? "已将\(self.scope)标为「\(name)」。"
                : Self.message(for: SpeakerAssignmentError.staleTranscript)
        }
    }

    func delete(_ profile: VoiceprintProfileSummary) {
        cancel()
        undoToken = nil
        run {
            try await self.library.delete(id: profile.id)
            return try await self.library.summaries()
        } apply: { profiles in
            self.profiles = profiles
            self.message = "已删除本机声纹。已有转录姓名不变。"
        }
    }

    func rebuildOriginals() {
        guard rememberVoices, enabled else { return }
        run {
            let count = try await self.library.rebuildOriginals(onlyOutdated: false)
            return (count, try await self.library.summaries())
        } apply: { count, profiles in
            self.profiles = profiles
            self.undoToken = nil
            self.message = "已在本机从 \(count) 段原声重建双模型特征。"
        }
    }

    func removeOriginal(_ id: UUID) {
        run {
            try await self.library.removeOriginal(id)
            return try await self.library.summaries()
        } apply: { profiles in
            self.profiles = profiles
            self.undoToken = nil
            self.message = "独立原声和由它重建的特征已删除，原有声纹仍保留。"
        }
    }

    func deleteAll() {
        cancel()
        undoToken = nil
        run {
            try await self.library.deleteAll()
        } apply: { _ in
            self.profiles = []
            self.message = "已删除全部本机声纹。会议录音和已有转录姓名未删除。"
        }
    }

    func cancel() {
        manualOffer = nil
        recovery?.cancel()
        recovery = nil
        token = UUID()
        operation?.cancel()
        operation = nil
        isWorking = false
        suggestion = nil
    }

    private func selectedSamples() async throws -> [Float] {
        guard let selection else { throw VoiceprintError.poorAudio }
        return try await reader.samples(meetingID: selection.meetingID, start: selection.start, end: selection.end, track: selection.track)
    }

    private func run<Value: Sendable>(
        onAudioFailure: ((VoiceprintError) -> Void)? = nil,
        onDuplicate: (() -> Void)? = nil,
        _ body: @escaping @MainActor () async throws -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) {
        guard operation == nil else { return }
        let current = UUID()
        token = current
        recovery = nil
        isWorking = true
        message = nil
        manualOffer = nil
        suggestion = nil
        let configurationTask = configurationTask
        operation = Task { [weak self] in
            do {
                await configurationTask?.value
                try Task.checkCancellation()
                let value = try await body()
                try Task.checkCancellation()
                guard let self, self.token == current else { return }
                // Every UI mutation after suspension is applied under this
                // generation check, not inside the asynchronous worker body.
                apply(value)
            } catch let offer as ManualVoiceOffer {
                guard let self, self.token == current else { return }
                self.manualOffer = offer
            } catch is CancellationError {
                // No stale UI/error or persisted enrollment after cancellation.
            } catch {
                guard let self, self.token == current else { return }
                if let reason = error as? VoiceprintError, let onAudioFailure,
                   reason == .multipleSpeakers || reason == .poorAudio {
                    onAudioFailure(reason)
                } else if error as? VoiceprintError == .duplicateSample, let onDuplicate {
                    onDuplicate()
                } else { self.message = Self.message(for: error) }
            }
            guard let self, self.token == current else { return }
            self.isWorking = false
            self.operation = nil
        }
    }

    static func message(for error: Error) -> String {
        switch error {
        case VoiceprintError.manualLimit: "手动样本已有 5 段。请先在声纹库移除不需要的样本，也可以只标注姓名。"
        case VoiceprintError.manualDependency: "这是最后一段自动识别样本。请先移除剩余的手动样本或独立原声，也可以在声纹库删除此人。"
        case VoiceprintError.disabled: "声纹库尚未启用。"
        case VoiceprintError.consentRequired: "请先确认已获得该发言人的同意。"
        case VoiceprintError.invalidName: "请输入 1 到 40 个字符的姓名。"
        case VoiceprintError.multipleSpeakers: "这段可能有多人讲话，可直接确认姓名。"
        case VoiceprintError.poorAudio: "请选择至少 5 秒、音量正常且无重叠的单人发言；最多使用前 20 秒。"
        case VoiceprintError.staleOperation: "声纹库或开关已更改，请重新操作。"
        case VoiceprintError.libraryFull: "本机最多保存 64 条声纹，请先删除不需要的条目。"
        case VoiceprintError.duplicateSample: "这段已录入或与已有样本高度重叠。请在「本场说话人」换一段。"
        case VoiceprintError.ownedByAnother: "这段已录给另一人。请在声纹库核对原样本后再录入。"
        case VoiceprintError.competingVoice: "与库中另一人的声音相近，未补录。请回听核对，换一段只有目标人物说话的录音。"
        case VoiceprintError.verificationMismatch: "第二个模型未能确认是同一人。请检查是否夹杂旁人说话，换一段再试。"
        case VoiceprintError.legacyNeedsAnother: "旧声纹需要再核对一段。请在 10 分钟内换一段不重叠的发言，回听后为同一人补录。第一段仅在内存中比对，通过后只保存第二段。"
        case VoiceprintError.legacySameClip: "两段发言有重叠。请换一个时间点，再为同一人补录。"
        case VoiceprintError.legacyMismatch: "两段新发言不够相似，都未保存。请核对姓名，重新选择清晰片段。"
        case VoiceprintError.legacyWeak: "与旧声纹的匹配较弱。可重新选择最初录入的那段发言，补全双模型声纹。"
        case VoiceprintError.inconsistent: "与已有样本的匹配较弱，未补录。请核对发言人，换一段更清晰的录音。"
        case VoiceprintError.sampleLimit: "这段未入选。可换一段更清晰或来自其他会议的发言。"
        case VoiceprintError.duplicateName: "此姓名已有声纹，请从已有姓名中选择。"
        case SpeakerAssignmentError.staleTranscript: "转录已更新，请重新选择要标注的段落。"
        default: "无法完成本地声纹操作；原录音、转录及已有声纹未被替换。请重试或检查本机模型。"
        }
    }
}

// This model can add one confirmed excerpt but has no transcript write callback.
// It is shared by the transcript editor and the listening queue.
@MainActor @Observable
final class VoiceClipRecovery: Identifiable {
    let id = UUID()
    let name: String
    let playback: VoiceReviewModel?
    private let meeting: UUID
    private let original: VoiceSampleSource
    private let library: LocalVoiceprintLibrary
    private let reader: VoiceprintClipReader
    private let settings: AppSettingsStore
    private(set) var excerpt: VoiceExcerpt?
    private(set) var busy = false
    private(set) var notice: String?
    private(set) var saved: UUID?
    private(set) var exhausted = false
    var manualOffer: ManualVoiceOffer?
    @ObservationIgnored private(set) var job: Task<Void, Never>?
    var canAdvance: Bool {
        !exhausted && (excerpt?.index ?? -1) + 1 < VoiceExcerpt.windows(in: original, meeting: meeting).count
    }

    init?(name: String, meeting: UUID, original: VoiceSampleSource, library: LocalVoiceprintLibrary,
          reader: VoiceprintClipReader, settings: AppSettingsStore, playback: VoiceReviewModel?) {
        guard !VoiceExcerpt.windows(in: original, meeting: meeting).isEmpty else { return nil }
        self.name = name
        self.meeting = meeting
        self.original = original
        self.library = library
        self.reader = reader
        self.settings = settings
        self.playback = playback
    }

    private func work(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, settings.localVoiceprintsEnabled, saved == nil else { return }
        busy = true
        notice = nil
        playback?.stop()
        manualOffer = nil
        job = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; job = nil }
            do {
                try Task.checkCancellation()
                try await action()
            } catch let offer as ManualVoiceOffer {
                if !Task.isCancelled { manualOffer = offer }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { notice = VoiceprintPanelModel.message(for: error) }
            }
        }
    }

    func findNext() {
        guard canAdvance else { return }
        let start = (excerpt?.index ?? -1) + 1
        work {
            let s = self.original
            let audio = try await self.reader.readClip(meetingID: self.meeting, start: Double(s.startMS)/1000,
                                                      end: Double(s.endMS)/1000, track: s.track)
            let found = try await self.library.cleanExcerpt(samples: audio, original: s, meeting: self.meeting,
                                                            startingAt: start)
            try Task.checkCancellation()
            if let found {
                self.excerpt = found
            } else {
                self.exhausted = true
                self.notice = self.excerpt == nil ? "没有找到清晰的单人片段，声纹未保存。" : "没有其他可用片段。"
            }
        }
    }

    func listen() {
        guard !busy, let excerpt, let playback else { return }
        if playback.meetings.isEmpty { playback.prepare(profiles: []) }
        playback.play(excerpt.id, source: excerpt.source)
    }

    func confirm(_ item: VoiceExcerpt, consent: Bool) {
        guard consent, item.id == excerpt?.id else { return }
        work {
            let s = item.source
            let samples = try await self.reader.samples(meetingID: self.meeting, start: Double(s.startMS)/1000,
                                                        end: Double(s.endMS)/1000, track: s.track)
            let existing = try await self.library.summaries().first {
                $0.name.localizedCaseInsensitiveCompare(self.name) == .orderedSame
            }
            try Task.checkCancellation()
            guard self.settings.localVoiceprintsEnabled else { throw VoiceprintError.disabled }
            self.saved = try await self.library.learn(name: self.name, samples: samples, consent: true, source: s,
                addingTo: existing?.id, expecting: item.revision, offerManual: true)
            self.notice = "已保存确认的单人片段。"
        }
    }

    func keepManual(_ offer: ManualVoiceOffer) {
        guard offer.source == excerpt?.source,
              offer.name.localizedCaseInsensitiveCompare(name) == .orderedSame else { return }
        work {
            self.saved = try await self.library.keepForReview(offer, consent: true)
            self.notice = "已保存手动样本，仅用于回听提示。"
        }
    }

    func cancel() {
        job?.cancel()
        playback?.stop()
        manualOffer = nil
    }
}
