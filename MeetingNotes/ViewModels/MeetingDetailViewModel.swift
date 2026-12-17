import Foundation
import Observation

enum MeetingDetailPrimaryAction: Equatable, Sendable {
    case unavailable
    case unavailableLocal
    case summarizeAndArchive
    case summarizeLocally
    case summarizing
    case archiveToNotion
    case localSummarySaved
    case archiving
    case archived

    var title: String {
        switch self {
        case .unavailable: "总结并同步"
        case .unavailableLocal: "生成总结"
        case .summarizeAndArchive: "总结并同步"
        case .summarizeLocally: "生成总结"
        case .summarizing: "正在总结"
        case .archiveToNotion: "同步到 Notion"
        case .localSummarySaved: "已保存到本机"
        case .archiving: "正在同步"
        case .archived: "已同步"
        }
    }

    var symbolName: String {
        switch self {
        case .unavailable, .unavailableLocal, .summarizeAndArchive,
             .summarizeLocally:
            "sparkles"
        case .summarizing, .archiving: "clock.arrow.circlepath"
        case .archiveToNotion: "square.and.arrow.up"
        case .localSummarySaved, .archived: "checkmark.circle.fill"
        }
    }

    var isEnabled: Bool {
        self == .summarizeAndArchive
            || self == .summarizeLocally
            || self == .archiveToNotion
    }
}

struct MeetingTranscriptEditTarget: Equatable, Sendable {
    let canonicalEntryID: UUID
    let correctionID: UUID?
    let transcriptIDs: [UUID]
    let anchorStartTime: TimeInterval
    let anchorEndTime: TimeInterval
    let source: TranscriptAudioSource
    let originalText: String

    init(
        canonicalEntryID: UUID,
        correctionID: UUID?,
        transcriptIDs: [UUID],
        anchorStartTime: TimeInterval,
        anchorEndTime: TimeInterval,
        source: TranscriptAudioSource,
        originalText: String
    ) {
        self.canonicalEntryID = canonicalEntryID
        self.correctionID = correctionID
        self.transcriptIDs = transcriptIDs
        self.anchorStartTime = anchorStartTime
        self.anchorEndTime = anchorEndTime
        self.source = source
        self.originalText = originalText
    }

    init(entry: CanonicalTranscriptEntry) {
        self.init(
            canonicalEntryID: entry.id,
            correctionID: entry.isManuallyEdited ? entry.id : nil,
            transcriptIDs: entry.transcriptIDs,
            anchorStartTime: entry.startTime,
            anchorEndTime: entry.endTime,
            source: entry.source,
            originalText: entry.text
        )
    }

    init(turn: TranscriptDisplayTurn) {
        self.init(
            canonicalEntryID: turn.canonicalEntryID,
            correctionID: turn.correctionID,
            transcriptIDs: turn.transcriptIDs,
            anchorStartTime: turn.startTime,
            anchorEndTime: turn.endTime,
            source: turn.source,
            originalText: turn.text
        )
    }

    func hasSameDraftIdentity(
        as other: MeetingTranscriptEditTarget
    ) -> Bool {
        switch (correctionID, other.correctionID) {
        case let (lhs?, rhs?):
            lhs == rhs
        case (nil, nil):
            canonicalEntryID == other.canonicalEntryID
        case (_?, nil), (nil, _?):
            false
        }
    }
}

struct MeetingTranscriptEditDraft: Equatable, Sendable {
    let target: MeetingTranscriptEditTarget
    let text: String
}

enum MeetingTranscriptDraftIdentity: Hashable, Sendable {
    case canonical(UUID)
    case correction(UUID)
}

extension MeetingTranscriptEditTarget {
    var draftIdentity: MeetingTranscriptDraftIdentity {
        if let correctionID {
            return .correction(correctionID)
        }
        return .canonical(canonicalEntryID)
    }
}

struct MeetingNoteEditDraft: Equatable, Sendable {
    let target: MeetingNoteDisplayItem
    let text: String
}

enum MeetingEditableDocumentField: Hashable, Sendable {
    case summaryOverview
    case summaryKeyPoint(Int)
    case summaryDecision(Int)
    case summaryActionTask(Int)
    case summaryActionOwner(Int)
    case detailedMinutesOverview
    case detailedMinutesSectionTitle(Int)
    case detailedMinutesSectionSpeaker(section: Int, speaker: Int)
    case detailedMinutesSectionContent(Int)
    case detailedMinutesDecision(Int)
    case detailedMinutesActionTask(Int)
    case detailedMinutesActionOwner(Int)
    case detailedMinutesOpenQuestion(Int)
}

private struct MeetingDetailLoadedSignature: Equatable {
    let id: UUID
    let contentRevision: Int
    let updatedAt: Date
    let title: String
    let state: RecordingState
    let endedAt: Date?
    let activeDuration: TimeInterval
    let speakerProcessingState: SpeakerProcessingState
    let speakerProcessingErrorCode: String?
    let notionSyncState: MeetingNotionSyncState
    let notionSyncErrorCode: String?
    let transcriptCount: Int
    let correctionCount: Int
    let bookmarkCount: Int
    let noteCount: Int
    let screenshotCount: Int

    init(meeting: MeetingRecord) {
        id = meeting.id
        contentRevision = meeting.contentRevision
        updatedAt = meeting.updatedAt
        title = meeting.title
        state = meeting.state
        endedAt = meeting.endedAt
        activeDuration = meeting.activeDuration
        speakerProcessingState = meeting.speakerProcessingState
        speakerProcessingErrorCode = meeting.speakerProcessingErrorCode
        notionSyncState = meeting.notionSyncState
        notionSyncErrorCode = meeting.notionSyncErrorCode
        transcriptCount = meeting.transcripts.count
        correctionCount = meeting.transcriptCorrections.count
        bookmarkCount = meeting.bookmarks.count
        noteCount = meeting.notes.count
        screenshotCount = meeting.screenshots.count
    }
}

private struct MeetingDocumentBaselineKey: Equatable {
    let id: UUID
    let contentRevision: Int
    let suggestedTitle: String
}

private struct MeetingTranscriptProjectionKey: Equatable {
    let meetingID: UUID
    let contentRevision: Int
    let transcriptCount: Int
    let correctionCount: Int
}

@MainActor
@Observable
final class MeetingDetailViewModel {
    let meetingID: UUID
    private let repository: MeetingRepository
    private let settingsStore: AppSettingsStore
    private let action: any SummarizeAndArchiving
    private let documentManager: (any MeetingDocumentManaging)?
    private let titleUpdater: any MeetingTitleUpdating
    private let speakerDiarizationRetryer:
        (any MeetingSpeakerDiarizationRetrying)?
    private let recordingPresentationStore:
        RecordingSessionPresentationStore?
    private let editAutosaver: MeetingEditAutosaver
    private let exactReplacement: MeetingExactReplacement
    private let fileStore: MeetingFileStore?
    private let voiceprintLibrary: LocalVoiceprintLibrary?
    private let voiceprintReader: VoiceprintClipReader?
    private let localASR: (any TranscriptionModelControlling)?
    @ObservationIgnored
    private let timelineProjectionCache = MeetingTimelineProjectionCache()
    @ObservationIgnored
    private var canonicalProjection: (key: MeetingTranscriptProjectionKey, entries: [CanonicalTranscriptEntry])?
    private(set) var canonicalProjectionBuildCount = 0
    @ObservationIgnored private var liveRawEntries: [CanonicalTranscriptEntry]?
    @ObservationIgnored private(set) var liveProjectionAppendCount = 0
    private(set) var rosterVersion = 0
    @ObservationIgnored private var rosterNames = [String:String]()
    @ObservationIgnored
    private var lastLoadedMeetingSignature: MeetingDetailLoadedSignature?
    @ObservationIgnored
    private(set) var documentBaselineDecodeCount = 0
    @ObservationIgnored
    private var summaryBaseline:
        (key: MeetingDocumentBaselineKey, value: GeneratedMeetingSummary)?
    @ObservationIgnored
    private var minutesBaseline:
        (key: MeetingDocumentBaselineKey, value: GeneratedDetailedMinutes?)?
    @ObservationIgnored
    private var isPersistingEdits = false

    private(set) var meeting: MeetingRecord?
    private(set) var timelineProjection:
        MeetingTimelineProjectionSnapshot = .empty
    private(set) var summaryDraft: GeneratedMeetingSummary?
    private(set) var detailedMinutesDraft: GeneratedDetailedMinutes?
    private(set) var isPerforming = false
    private(set) var operationState: RecordingState?
    private(set) var errorMessage: String?
    private(set) var isRenaming = false
    private(set) var renameErrorMessage: String?
    private(set) var isRetryingSpeakerDiarization = false
    @ObservationIgnored
    private var speakerRetryTask: Task<Void, Never>?
    private(set) var speakerDiarizationRetryErrorMessage: String?
    private(set) var speakerNameErrorMessage: String?
    private(set) var speakerReviewErrorMessage: String?
    private var lastSpeakerBatchReceipt: SpeakerBatchAssignmentReceipt?
    private(set) var replacementPreview: MeetingExactReplacementPreview?
    private(set) var replacementErrorMessage: String?
    private(set) var notionSyncErrorMessage: String?
    private(set) var timelineErrorMessage: String?
    var selectedDocumentKind: MeetingDocumentKind = .summary
    private(set) var generationProgress: String?
    private(set) var documentRecoveryFailed = false
    @ObservationIgnored private var generationTask: Task<Void, Never>?
    private var hasUsableTranscript = false

    func startDocumentGeneration(replacingManualEdits: Bool = false, automatic: Bool = false) {
        guard generationTask == nil, documentOperation == .idle else { return }
        if automatic {
            guard settingsStore.automaticSummary, let meeting, meeting.endedAt != nil, meeting.state == .ready,
                  meeting.summary == nil, !hasPendingEdits else { return }
            selectedDocumentKind = .summary
        }
        generationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.generationTask = nil }
            if !Task.isCancelled { await self.generateSelectedDocument(replacingManualEdits: replacingManualEdits) }
        }
    }

    func cancelGeneration() { generationTask?.cancel() }
    func waitForGeneration() async { await generationTask?.value }

    private(set) var documentOperation: MeetingDocumentOperation = .idle
    private var summaryDocumentErrorMessage: String?
    private var detailedMinutesDocumentErrorMessage: String?
    private var dismissedSpeakerProcessingWarningKey: String?
    @ObservationIgnored
    private var pendingTranscriptDraftsByIdentity:
        [MeetingTranscriptDraftIdentity: PendingTranscriptDraft] = [:]
    @ObservationIgnored
    private var pendingTranscriptDraftOrder:
        [MeetingTranscriptDraftIdentity] = []
    @ObservationIgnored
    private var pendingNoteDraftsByID: [UUID: PendingNoteDraft] = [:]
    @ObservationIgnored
    private var pendingNoteDraftOrder: [UUID] = []
    private(set) var draftBoundaryRevision = 0
    private var summaryDraftToken: UUID?
    private var detailedMinutesDraftToken: UUID?

    init(
        meetingID: UUID,
        repository: MeetingRepository,
        settingsStore: AppSettingsStore,
        action: any SummarizeAndArchiving,
        documentManager: (any MeetingDocumentManaging)? = nil,
        titleUpdater: any MeetingTitleUpdating,
        speakerDiarizationRetryer:
            (any MeetingSpeakerDiarizationRetrying)? = nil,
        recordingPresentationStore:
            RecordingSessionPresentationStore? = nil,
        editAutosaver: MeetingEditAutosaver? = nil,
        exactReplacement: MeetingExactReplacement? = nil,
        fileStore: MeetingFileStore? = nil,
        voiceprintLibrary: LocalVoiceprintLibrary? = nil,
        voiceprintReader: VoiceprintClipReader? = nil,
        localASR: (any TranscriptionModelControlling)? = nil
    ) {
        self.meetingID = meetingID
        self.repository = repository
        self.settingsStore = settingsStore
        self.action = action
        self.documentManager = documentManager
        self.titleUpdater = titleUpdater
        self.speakerDiarizationRetryer = speakerDiarizationRetryer
        self.recordingPresentationStore = recordingPresentationStore
        self.editAutosaver = editAutosaver ?? MeetingEditAutosaver()
        self.exactReplacement = exactReplacement
            ?? MeetingExactReplacement(repository: repository)
        self.fileStore = fileStore
        self.voiceprintLibrary = voiceprintLibrary
        self.voiceprintReader = voiceprintReader
        self.localASR = localASR
        meeting = try? repository.meeting(id: meetingID)
        lastLoadedMeetingSignature = meeting.map(
            MeetingDetailLoadedSignature.init
        )
        synchronizeCleanDocumentDrafts()
        refreshTimelineProjection()
    }

    var transcriptDrafts: [MeetingTranscriptEditDraft] {
        _ = draftBoundaryRevision
        return pendingTranscriptDraftOrder.compactMap {
            pendingTranscriptDraftsByIdentity[$0]?.draft
        }
    }

    var noteDrafts: [MeetingNoteEditDraft] {
        _ = draftBoundaryRevision
        return pendingNoteDraftOrder.compactMap {
            pendingNoteDraftsByID[$0]?.draft
        }
    }

    var localSaveState: MeetingLocalSaveState {
        editAutosaver.state
    }

    var timelineProjectionBuildCount: Int {
        timelineProjectionCache.fullRebuildCount
            + timelineProjectionCache.incrementalAppendCount
    }

    var canEvictFromDetailCache: Bool {
        if case .failed = localSaveState { return false }
        return !hasPendingEdits && !isPersistingEdits && !isPerforming && !isRenaming
            && !isRetryingSpeakerDiarization && speakerRetryTask == nil && generationTask == nil
            && documentOperation == .idle && preparation == nil && !isRecordingActive
            && replacementPreview == nil && lastSpeakerBatchReceipt == nil
    }

    var hasPendingEdits: Bool {
        !pendingTranscriptDraftsByIdentity.isEmpty
            || !pendingNoteDraftsByID.isEmpty
            || summaryDraftToken != nil
            || detailedMinutesDraftToken != nil
    }

    func displayedActiveDuration(
        at monotonicTime: TimeInterval
    ) -> TimeInterval {
        recordingPresentationStore?.activeDuration(
            for: meetingID,
            at: monotonicTime
        ) ?? meeting?.activeDuration ?? 0
    }

    var primaryAction: MeetingDetailPrimaryAction {
        guard let state = meeting?.state else {
            return .unavailableLocal
        }
        if isPerforming {
            return switch operationState ?? state {
            case .summaryReady:
                .localSummarySaved
            case .archiving:
                .archiving
            case .archived:
                .localSummarySaved
            default:
                .summarizing
            }
        }
        return switch state {
        case .ready:
            .summarizeLocally
        case .summarizing: .summarizing
        case .summaryReady:
            .localSummarySaved
        case .archiving: .archiving
        case .archived: .localSummarySaved
        default:
            .unavailableLocal
        }
    }

    var isNotionArchivingEnabled: Bool {
        settingsStore.isNotionArchivingEnabled
    }

    var canGenerateSelectedDocument: Bool {
        guard documentManager != nil,
              documentOperation == .idle,
              !isPerforming,
              !isRenaming,
              !isRetryingSpeakerDiarization,
              let meeting else {
            return false
        }
        let state = meeting.state
        let isStable = state == .ready
            || state == .summaryReady
            || state == .archived
        return isStable && hasUsableTranscript
    }

    var selectedDocumentArchiveButtonTitle: String? {
        notionSyncButtonTitle
    }

    var canArchiveSelectedDocumentToNotion: Bool {
        canSyncMeetingToNotion
    }

    var notionSyncButtonTitle: String? {
        guard isNotionArchivingEnabled, hasAnyLocalDocument else {
            return nil
        }
        return "同步到 Notion"
    }

    var notionSyncStatusTitle: String? {
        guard notionSyncButtonTitle != nil, let meeting else { return nil }
        if documentOperation == .syncingNotion
            || meeting.notionSyncState == .syncing {
            return "正在同步"
        }
        if meeting.notionSyncState == .failed {
            return "同步失败"
        }
        if meeting.notionSyncState == .synced,
           meeting.notionSyncedContentRevision == meeting.contentRevision {
            return "已同步"
        }
        if let syncedRevision = meeting.notionSyncedContentRevision,
           syncedRevision < meeting.contentRevision {
            return "有本地更改待同步"
        }
        return "尚未同步"
    }

    var canSyncMeetingToNotion: Bool {
        guard documentManager != nil,
              notionSyncButtonTitle != nil,
              canStartDocumentOperation,
              meeting?.notionSyncState != .syncing,
              let state = meeting?.state else {
            return false
        }
        return state == .ready
            || state == .summaryReady
            || state == .archived
    }

    var isDocumentOperationInProgress: Bool {
        documentOperation != .idle
    }

    func archiveStatus(
        for kind: MeetingDocumentKind
    ) -> MeetingDocumentArchiveState {
        switch kind {
        case .summary:
            meeting?.summary?.archiveState ?? .localOnly
        case .detailedMinutes:
            meeting?.detailedMinutes?.archiveState ?? .localOnly
        }
    }

    func documentErrorMessage(for kind: MeetingDocumentKind) -> String? {
        switch kind {
        case .summary: summaryDocumentErrorMessage
        case .detailedMinutes: detailedMinutesDocumentErrorMessage
        }
    }

    func dismissDocumentError(for kind: MeetingDocumentKind) {
        setDocumentErrorMessage(nil, for: kind)
    }

    var selectedDocumentRequiresRegenerationConfirmation: Bool {
        switch selectedDocumentKind {
        case .summary:
            summaryDraftToken != nil
                || meeting?.summary?.isManuallyEdited == true
        case .detailedMinutes:
            detailedMinutesDraftToken != nil
                || meeting?.detailedMinutes?.isManuallyEdited == true
        }
    }

    func generateSelectedDocument(
        replacingManualEdits: Bool = false
    ) async {
        guard replacingManualEdits
                || !selectedDocumentRequiresRegenerationConfirmation else {
            return
        }
        if hasPendingEdits {
            await flushEdits()
            guard !hasPendingEdits else {
                setDocumentErrorMessage(
                    "本地修改尚未安全保存，请重试后再重新生成。",
                    for: selectedDocumentKind
                )
                return
            }
        }
        guard canGenerateSelectedDocument,
              let documentManager else { return }
        let kind = selectedDocumentKind
        documentOperation = .generating(kind)
        let provider = settingsStore.codexDocuments ? "Codex" : "DeepSeek"
        let display = settingsStore.codexDocuments ? "Codex · " + settingsStore.codexDocumentSelection.label : provider
        generationProgress = display + " 正在生成…"
        setDocumentErrorMessage(nil, for: kind)
        defer {
            documentOperation = .idle
            generationProgress = nil
            load()
        }
        let progress: @Sendable (String) async -> Void = { [weak self] step in
            await self?.showProgress(display + " · " + step)
        }
        let issue: @Sendable (String) async -> Void = { [weak self] message in
            await self?.setDocumentErrorMessage(message, for: kind)
        }
        do {
            try await DocumentRun.$progress.withValue(progress) {
                try await DocumentRun.$issue.withValue(issue) {
                    try Task.checkCancellation()
                    try await self.performGeneration(documentManager, kind: kind, replacingManualEdits: replacingManualEdits)
                }
            }
        } catch where Self.isCancellation(error) {
            setDocumentErrorMessage("已取消生成，已有内容保留。", for: kind)
        } catch {
            if documentErrorMessage(for: kind) == nil {
                setDocumentErrorMessage(Self.documentMessage(for: error, provider: provider), for: kind)
            }
        }
    }

    private func showProgress(_ value: String) { generationProgress = value }

    private func performGeneration(_ documentManager: any MeetingDocumentManaging, kind: MeetingDocumentKind,
                                   replacingManualEdits: Bool) async throws {
        if replacingManualEdits {
            try await documentManager.generate(
                meetingID: meetingID,
                kind: kind,
                replacingManualEdits: true
            )
        } else {
            try await documentManager.generate(
                meetingID: meetingID,
                kind: kind
            ) { [weak self] operation in
                self?.documentOperation = operation
                if case .archiving = operation {
                    self?.load()
                }
            }
        }
    }

    func archiveSelectedDocumentToNotion() async {
        await syncMeetingToNotion()
    }

    func syncMeetingToNotion() async {
        if hasPendingEdits {
            await flushEdits()
            guard !hasPendingEdits else {
                notionSyncErrorMessage =
                    "本地修改尚未安全保存，请重试后再同步到 Notion。"
                return
            }
        }
        guard canSyncMeetingToNotion,
              let documentManager else { return }
        documentOperation = .syncingNotion
        notionSyncErrorMessage = nil
        defer {
            documentOperation = .idle
            load()
        }

        do {
            try await documentManager.syncToNotion(
                meetingID: meetingID
            ) { [weak self] operation in
                self?.documentOperation = operation
            }
        } catch where Self.isCancellation(error) {
            // Cancellation restores the persisted meeting-level sync state.
        } catch {
            notionSyncErrorMessage = Self.documentMessage(for: error)
        }
    }

    var speakerProcessingState: SpeakerProcessingState {
        meeting?.speakerProcessingState ?? .notRequested
    }

    var speakerDisplayNames: [String: String] {
        meeting?.speakerDisplayNames ?? [:]
    }

    var frequentSpeakerNames: [String] {
        settingsStore.frequentSpeakerNames
    }

    @discardableResult
    func renameSpeaker(_ speakerID: String, to displayName: String) -> Bool {
        guard let normalizedName = AppSettingsStore.normalizedSpeakerNames(
            [displayName]
        ).first else {
            speakerNameErrorMessage = "请输入 1 到 40 个字符的名称。"
            return false
        }

        speakerNameErrorMessage = nil
        do {
            try repository.setSpeakerDisplayName(
                meetingID: meetingID,
                speakerID: speakerID,
                displayName: normalizedName
            )
            settingsStore.rememberSpeakerName(normalizedName)
            load()
            return true
        } catch let error as SpeakerNameRepositoryError {
            speakerNameErrorMessage = switch error {
            case .invalidDisplayName:
                "请输入 1 到 40 个字符的名称。"
            case .speakerNotFound:
                "找不到这个说话人，请重新分离后再试。"
            }
            return false
        } catch {
            speakerNameErrorMessage = "无法保存说话人名称，请稍后重试。"
            return false
        }
    }

    @discardableResult
    func clearSpeakerName(_ speakerID: String) -> Bool {
        speakerNameErrorMessage = nil
        do {
            try repository.clearSpeakerDisplayName(
                meetingID: meetingID,
                speakerID: speakerID
            )
            load()
            return true
        } catch {
            speakerNameErrorMessage = "无法恢复默认名称，请稍后重试。"
            return false
        }
    }

    func dismissSpeakerNameError() {
        speakerNameErrorMessage = nil
    }

    func retryClip(_ target: MeetingTranscriptEditTarget, language: String?) async throws -> String {
        guard let localASR, let voiceprintReader, let meeting, meeting.endedAt != nil,
              !meeting.state.blocksCaptureSettingsChanges else { throw VoiceprintError.staleOperation }
        let samples = try await voiceprintReader.readClip(meetingID: meetingID, start: target.anchorStartTime,
            end: target.anchorEndTime, track: Self.voiceTrack(for: target.source, meeting: meeting))
        let service = try await localASR.service(mode: settingsStore.transcriptionQualityMode)
        try Task.checkCancellation()
        let terms = MeetingProjects.shared.terms(in: MeetingProjects.shared.project(of: meetingID)).prefix(60).map(\.preferred)
        let result: [TranscriptDraft]
        if let whisper = service as? WhisperKitTranscriptionService {
            result = try await whisper.transcribe(samples: samples, startingAt: target.anchorStartTime,
                                                  terms: terms, language: language)
        } else {
            result = try await service.transcribe(samples: samples, startingAt: target.anchorStartTime)
        }
        return result.map(\.text).joined(separator: " ")
    }

    func useRetry(_ result: String, target: MeetingTranscriptEditTarget, revision: Int) async -> Bool {
        guard let meeting, meeting.contentRevision == revision, !hasPendingEdits,
              !meeting.state.blocksCaptureSettingsChanges, !result.isEmpty,
              let turn = TranscriptDisplayPolicy.turns(from: MeetingDetailTranscriptProjection.entries(for: meeting),
                bookmarks: meeting.bookmarks).first(where: { $0.transcriptIDs == target.transcriptIDs }),
              MeetingTranscriptEditTarget(turn: turn) == target else { return false }
        updateTranscriptDraft(result, for: target)
        await flushEdits()
        return !hasPendingEdits
    }

    var supportsVoiceprints: Bool { voiceprintLibrary != nil && voiceprintReader != nil }

    func voiceprintPanel(for target: MeetingTranscriptEditTarget? = nil, group: VoiceGroup? = nil) -> VoiceprintPanelModel? {
        guard let voiceprintLibrary, let voiceprintReader else { return nil }
        var selection: VoiceprintSelection?
        let revision = meeting?.contentRevision
        var speaker: String?
        var canNameGroup = false
        if let target, let meeting, meeting.endedAt != nil, !meeting.state.blocksCaptureSettingsChanges {
            let ids = Set(target.transcriptIDs)
            let rows = meeting.transcripts.filter { ids.contains($0.id) }
            if !ids.isEmpty, rows.count == ids.count, rows.allSatisfy(\.isFinal) {
                let oneSource = Set(rows.map(\.source)).count == 1
                let clean = oneSource && rows.allSatisfy {
                    $0.attributionStatus != .overlapping &&
                    $0.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue &&
                    $0.sourceEvidence != .possibleEcho
                }
                let speakers = Set(rows.compactMap(\.speakerID))
                if speakers.count == 1, rows.allSatisfy({ $0.speakerID != nil }) {
                    speaker = speakers.first
                    canNameGroup = rows.allSatisfy {
                        $0.attributionStatus == .attributed || $0.attributionStatus == .manuallyAssigned
                    }
                }
                selection = .init(meetingID: meetingID,
                    start: max(target.anchorStartTime, rows.map(\.startTime).min()!),
                    end: min(target.anchorEndTime, rows.map(\.endTime).max()!),
                    canEnroll: !meeting.audioRemoved && clean && speakers.count == 1 && rows.allSatisfy {
                        $0.speakerID != nil && ($0.attributionStatus == .attributed || $0.attributionStatus == .manuallyAssigned)
                    }, canMatch: clean && !meeting.audioRemoved, canListen: !meeting.audioRemoved, track: Self.voiceTrack(for: target.source, meeting: meeting))
            }
        }
        let panel = VoiceprintPanelModel(library: voiceprintLibrary, reader: voiceprintReader,
            settings: settingsStore, repository: repository, selection: selection) { [weak self] name in
                guard let self, let target, let revision, let current = try? self.repository.meeting(id: self.meetingID),
                      current.contentRevision == revision, !self.hasPendingEdits,
                      !current.state.blocksCaptureSettingsChanges else { return false }
                return self.confirmVoiceprintName(name, for: target)
            }
        guard let meeting, let target, let selection, let speaker, let revision else { return panel }
        let members = MeetingSpeakerIdentities(meeting: meeting).members(of: speaker)
        let fromRoster = group.map { group in
            members.contains(group.id) && (MeetingTranscriptEditTarget(turn: group.first) == target ||
                group.windows.contains { MeetingTranscriptEditTarget(turn: $0) == target })
        } ?? false
        let existing = meeting.speakerDisplayNames[speaker]
        panel.originalName = existing
        panel.enrollmentName = existing ?? ""
        let count = meeting.transcripts.lazy.filter { $0.isFinal && $0.speakerID.map(members.contains) == true }.count
        if fromRoster || (canNameGroup && count > target.transcriptIDs.count) {
            panel.groupSize = count
            panel.groupLabel = existing ?? TranscriptSpeakerLabelPolicy.label(speakerID: speaker,
                source: target.source) ?? "此说话人"
            panel.applyNameToGroup = fromRoster
            if fromRoster, existing == nil { panel.priorLabel = group?.priorLabel }
            panel.nameGroup = { [weak self] name in
                guard let self, let current = try? self.repository.meeting(id: selection.meetingID),
                      current.contentRevision == revision, current.speakerDisplayNames[speaker] == existing,
                      !self.hasPendingEdits, !current.state.blocksCaptureSettingsChanges,
                      current.transcripts.contains(where: { $0.speakerID == speaker && $0.isFinal }) else { return false }
                return self.renameSpeaker(speaker, to: name)
            }
        }
        return panel
    }

    var voiceEnabled: Bool { settingsStore.localVoiceprintsEnabled }

    @ObservationIgnored private var voiceInputCache: (version: Int, unsafe: Set<UUID>, labels: [String:String])?
    @ObservationIgnored private var voiceGroupCache: (version: Int, groups: [VoiceGroup])?
    @ObservationIgnored private var voiceMatchCache: (version: Int, library: UUID, candidates: [FamiliarVoice])?

    private func voiceInputs(_ meeting: MeetingRecord) -> (unsafe: Set<UUID>, labels: [String:String]) {
        if let cached = voiceInputCache, cached.version == canonicalProjectionBuildCount {
            return (cached.unsafe, cached.labels)
        }
        let unsafe = Set(meeting.transcripts.compactMap { row -> UUID? in
            guard row.isFinal, row.speakerID != nil, row.sourceEvidence != .possibleEcho,
                  row.attributionStatus == .attributed || row.attributionStatus == .manuallyAssigned,
                  row.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue else { return row.id }
            return nil
        })
        let labels = VoiceEnvironment.partialNames(meeting)
        voiceInputCache = (canonicalProjectionBuildCount, unsafe, labels)
        return (unsafe, labels)
    }

    func voiceGroups(extended: Bool = false) -> [VoiceGroup] {
        guard let meeting, let canonicalProjection else { return [] }
        if !extended, let cached = voiceGroupCache, cached.version == canonicalProjectionBuildCount { return cached.groups }
        let (unsafe, evidence) = voiceInputs(meeting)
        var groups = VoiceGroup.make(canonicalProjection.entries, excluding: unsafe, preserveAll: extended,
                                     names: meeting.speakerDisplayNames)
        for i in groups.indices { groups[i].priorLabel = evidence[groups[i].id] }
        if !extended { voiceGroupCache = (canonicalProjectionBuildCount, groups) }
        return groups
    }

    // Preparation belongs to the meeting, so navigation and automatic summary
    // cannot cancel it. Keep transient results outside transcript and enrollment.
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var preparationID = UUID()
    @ObservationIgnored private var preparingVersion: Int?
    private(set) var preparingVoices = false
    private(set) var voiceNotice: String?
    private(set) var voiceProfileNames: [String] = []
    private(set) var skippedVoices: Set<String> = []
    private(set) var preparedRevision: UUID?
    // A preview and a completed pass use the same library revision.
    private(set) var voiceResultsID = UUID()
    private var preparedVersion: Int?
    private var detectedVoices: [String: PreparedVoice] = [:]

    var preparedVoices: [String: PreparedVoice] {
        guard voiceEnabled, preparedVersion == rosterVersion,
              meeting?.audioRemoved == false else { return [:] }
        if skippedVoices.isEmpty { return detectedVoices }
        return detectedVoices.filter { !skippedVoices.contains($0.key) }
    }

    var recognizedNames: [String:String] {
        preparedVoices.compactMapValues { $0.automatic ? $0.suggestion.name : nil }
    }

    var locatedVoices: [String:PreparedVoice] {
        preparedVoices.filter { $0.value.groupOnly && !$0.value.replay.isEmpty }
    }

    func cancelVoicePreparation() {
        preparationID = UUID()
        preparation?.cancel()
        preparation = nil
        preparingVoices = false
        preparingVersion = nil
        clearVoiceResults()
    }

    private func clearVoiceResults() {
        preparedRevision = nil
        preparedVersion = nil
        detectedVoices = [:]
        voiceProfileNames = []
        voiceNotice = nil
        voiceResultsID = UUID()
    }

    func waitForVoicePreparation() async { await preparation?.value }

    func prepareMeetingVoices(force: Bool = false) {
        guard let meeting, meeting.endedAt != nil, !meeting.state.blocksCaptureSettingsChanges,
              !meeting.audioRemoved else { cancelVoicePreparation(); return }
        let hidden = settingsStore.skippedSpeakerKeys()
        let nextSkipped: Set<String> = hidden.isEmpty ? [] : Set(voiceGroups().filter {
            hidden.contains($0.skipKey(meeting: meetingID))
        }.map(\.id))
        if nextSkipped != skippedVoices { skippedVoices = nextSkipped }
        guard let library = voiceprintLibrary, let reader = voiceprintReader, voiceEnabled else {
            cancelVoicePreparation()
            return
        }
        let version = rosterVersion
        if !force && preparingVersion == version { return }
        if force || preparedVersion != version { cancelVoicePreparation() }
        let stamp = UUID()
        preparationID = stamp
        preparingVersion = version
        preparingVoices = preparedVersion != version
        preparation = Task(priority: .utility) { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if preparationID == stamp {
                    preparingVersion = nil
                    preparingVoices = false
                    preparation = nil
                }
            }
            do {
                let token = await library.currentRevision()
                try Task.checkCancellation()
                if preparedVersion == version, preparedRevision == token, voiceNotice == nil { return }
                preparingVoices = true
                if preparedVersion != nil || preparedRevision != nil { clearVoiceResults() }
                let known = try await library.summaries()
                try Task.checkCancellation()
                guard stamp == preparationID, version == rosterVersion,
                      voiceEnabled else { return }
                let groups = known.isEmpty ? [] : voiceGroups(extended: true)
                let skipped = skippedVoices
                voiceProfileNames = AppSettingsStore.normalizedSpeakerNames(known.map(\.name))
                let names = meeting.speakerDisplayNames
                let eligible = groups.filter {
                    names[$0.id] == nil && $0.priorLabel == nil && !skipped.contains($0.id)
                }
                let tracks = Dictionary(grouping: eligible.flatMap(\.groupingWindows)) {
                    Self.voiceTrack(for: $0.source, meeting: meeting)
                }
                let timeline = ContinuousVoiceScan.regions(entries: canonicalProjection?.entries ?? [],
                    excluding: voiceInputs(meeting).unsafe, groups: eligible) {
                    Self.voiceTrack(for: $0, meeting: meeting)
                }
                let analysis = try await reader.prepareRoster(meetingID: meetingID, groups: eligible,
                    tracks: tracks, library: library, timeline: timeline, preview: { [weak self] matches in
                        await self?.publishVoiceResults(matches, eligible: eligible, known: known,
                            token: token, version: version, stamp: stamp)
                    })
                await publishVoiceResults(analysis.matches, eligible: eligible, known: known,
                    token: token, version: version, stamp: stamp, partial: analysis.partial)
            } catch {
                guard !Task.isCancelled, stamp == preparationID else { return }
                clearVoiceResults()
                if voiceEnabled { voiceNotice = "声纹比对未完成，可手动标注或重新识别。" }
            }
        }
    }

    private func publishVoiceResults(_ matches: [String:PreparedVoice], eligible: [VoiceGroup],
                                     known: [VoiceprintProfileSummary], token: UUID, version: Int,
                                     stamp: UUID, partial: Bool = false) async {
        let current = await voiceprintLibrary?.currentRevision()
        guard !Task.isCancelled, stamp == preparationID, preparingVersion == version else { return }
        guard version == rosterVersion, current == token, voiceEnabled,
              let meeting, !meeting.audioRemoved, meeting.endedAt != nil,
              !meeting.state.blocksCaptureSettingsChanges,
              canonicalProjection?.key.contentRevision == meeting.contentRevision else {
            clearVoiceResults()
            return
        }
        var results = [String: PreparedVoice]()
        let references = Dictionary(grouping: known) { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        for group in eligible where !skippedVoices.contains(group.id) {
            guard let match = matches[group.id], match.suggestion.revision == token else { continue }
            let key = match.suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let profiles = references[key] else { continue }
            let rejected = group.groupingWindows.contains { clip in
                profiles.contains { profile in
                    settingsStore.hasRejectedVoice(ProjectHash.key(meetingID.uuidString, group.id,
                        profile.id.uuidString, clip.id.uuidString))
                }
            }
            let rejectedSegment = match.replay.keys.contains { id in
                profiles.contains { profile in
                    settingsStore.hasRejectedVoice(ProjectHash.key(meetingID.uuidString, group.id,
                        profile.id.uuidString, id.uuidString))
                }
            }
            if !rejected && !rejectedSegment { results[group.id] = match }
        }
        detectedVoices = results
        preparedRevision = token
        preparedVersion = version
        voiceNotice = partial ? "部分音轨未完成识别，仍可手动标注。" : nil
        voiceResultsID = UUID()
    }

    func saveVoiceRoster(names: [String:String], skipped: Set<String>, revision: Int,
                         libraryRevision: UUID?, expectedRoster: Int? = nil,
                         expectedResults: UUID? = nil) async throws {
        await flushEdits()
        try Task.checkCancellation()
        if let libraryRevision {
            guard let library = voiceprintLibrary, await library.currentRevision() == libraryRevision,
                  voiceEnabled else { throw VoiceprintError.staleOperation }
        }
        guard !hasPendingEdits, !isDocumentOperationInProgress, !isRetryingSpeakerDiarization else {
            throw VoiceprintError.staleOperation
        }
        load()
        let groups = voiceGroups()
        guard let meeting, !meeting.audioRemoved,
              expectedResults.map({ $0 == voiceResultsID && !preparingVoices && preparedRevision == libraryRevision }) ?? true,
              expectedRoster.map({ $0 == rosterVersion }) ?? (meeting.contentRevision == revision),
              skipped.isDisjoint(with: names.keys),
              skipped.union(names.keys).isSubset(of: Set(groups.map(\.id))),
              skipped.isDisjoint(with: meeting.speakerDisplayNames.keys) else { throw VoiceprintError.staleOperation }
        try Task.checkCancellation()
        try repository.confirmSpeakerNames(meetingID: meetingID, expectedRevision: meeting.contentRevision, names: names)
        let keys = groups.filter { skipped.contains($0.id) }.map { $0.skipKey(meeting: meetingID) }
        settingsStore.markSpeakersSkipped(keys, skipped: true)
        skippedVoices.formUnion(skipped)
        for name in Set(names.values).sorted() { settingsStore.rememberSpeakerName(name) }
        load()
        prepareMeetingVoices()
    }

    func restoreSkippedVoices() {
        settingsStore.markSpeakersSkipped(voiceGroups().map { $0.skipKey(meeting: meetingID) }, skipped: false)
        skippedVoices = []
        prepareMeetingVoices(force: true)
    }

    func learningModel() -> VoiceLearningModel? {
        guard let voiceprintLibrary, let voiceprintReader, voiceEnabled else { return nil }
        return VoiceLearningModel(repository: repository,library: voiceprintLibrary,reader: voiceprintReader,
                                  settings: settingsStore,preferred: meetingID)
    }

    private var voicePromptKey: String { ProjectHash.key("voice-prompt",meetingID.uuidString) }

    func deferVoicePrompt() {
        settingsStore.deferVoiceQuestion(voicePromptKey,until: Date().addingTimeInterval(86_400))
    }

    func canAskAbout(_ group: VoiceGroup, profiles: [VoiceprintProfileSummary] = []) -> Bool {
        guard group.priorLabel == nil, speakerDisplayNames[group.id] == nil,
              !settingsStore.skippedSpeakerKeys().contains(group.skipKey(meeting: meetingID)) else { return false }
        guard !settingsStore.questionHidden(voicePromptKey) else { return false }
        let meetingKey = ProjectHash.key("voice-source",meetingID.uuidString)
        let key = ProjectHash.key("voice-ask-group",meetingKey,group.id)
        guard !settingsStore.questionHidden(key), let meeting else { return false }
        let pending = VoiceLearning.plan(groups: [group], meeting: meetingID, online: meeting.mode == .online,
                                         names: [:], profiles: profiles)
        return pending.contains { !settingsStore.hasRejectedVoice($0.key) }
    }

    func voiceProfiles() async throws -> [VoiceprintProfileSummary] {
        guard voiceEnabled, let voiceprintLibrary else { return [] }
        return try await voiceprintLibrary.summaries()
    }

    func voiceProfileCount() async throws -> Int {
        guard voiceEnabled, let voiceprintLibrary else { return 0 }
        return try await voiceprintLibrary.summaries().count
    }

    func rejectVoice(_ match: FamiliarVoice) {
        settingsStore.rejectVoice(match.rejectionKey(meeting: meetingID))
        detectedVoices[match.id] = nil
        voiceResultsID = UUID()
    }

    private func allowed(_ voice: FamiliarVoice) -> Bool {
        !settingsStore.hasRejectedVoice(voice.rejectionKey(meeting: meetingID))
    }

    func familiarVoices(extended: Bool = false) async throws -> [FamiliarVoice] {
        guard let library = voiceprintLibrary, let reader = voiceprintReader, let meeting, meeting.endedAt != nil,
              !meeting.state.blocksCaptureSettingsChanges, voiceEnabled else { throw VoiceprintError.disabled }
        guard !(try await library.summaries()).isEmpty else { return [] }
        let libraryRevision = await library.currentRevision()
        let revision = meeting.contentRevision
        let version = canonicalProjectionBuildCount
        let names = meeting.speakerDisplayNames
        if !extended, let cached = voiceMatchCache, cached.version == version, cached.library == libraryRevision {
            return cached.candidates.filter { names[$0.id] == nil && !skippedVoices.contains($0.id) && allowed($0) }
        }
        let selected = voiceGroups(extended: extended).filter {
            names[$0.id] == nil && $0.priorLabel == nil && !skippedVoices.contains($0.id)
        }
            .flatMap { extended ? $0.reviewWindows : $0.automatic }
        let tracks = Dictionary(grouping: selected) { Self.voiceTrack(for: $0.source, meeting: meeting) }
        var suggestions: [UUID: VoiceprintSuggestion] = [:]
        for (track, windows) in tracks {
            try Task.checkCancellation()
            let values = try await reader.scan(meetingID: meetingID, track: track, turns: windows, library: library, extended: extended)
            suggestions.merge(values) { current, _ in current }
        }
        var result: [FamiliarVoice] = []
        for group in Dictionary(grouping: selected, by: { $0.speakerID ?? "" }).values {
            let votes = group.compactMap { turn in suggestions[turn.id].map { (turn, $0) } }
            if var candidate = FamiliarVoice.decide(votes, expected: group.count) {
                candidate.meetingRevision = revision
                candidate.extended = extended
                result.append(candidate)
            }
        }
        try Task.checkCancellation()
        guard version == canonicalProjectionBuildCount, revision == meeting.contentRevision,
              libraryRevision == (await library.currentRevision()), voiceEnabled else { throw VoiceprintError.staleOperation }
        result.sort { $0.speakerID < $1.speakerID }
        if !extended { voiceMatchCache = (version, libraryRevision, result) }
        return result.filter { allowed($0) }
    }

    func acceptVoice(_ candidate: FamiliarVoice, wholeGroup: Bool = false, confirmed: Set<UUID> = []) async -> Bool {
        guard let voiceprintLibrary, let name = try? await voiceprintLibrary.confirmedName(for: candidate.suggestion),
              !Task.isCancelled, !hasPendingEdits, voiceEnabled, allowed(candidate),
              let meeting = try? repository.meeting(id: meetingID), !meeting.state.blocksCaptureSettingsChanges,
              meeting.contentRevision == candidate.meetingRevision,
              meeting.speakerDisplayNames[candidate.speakerID] == nil else { return false }
        guard !wholeGroup || candidate.supportedIDs.isEmpty else { return false }
        let ids = candidate.selected(confirmed).flatMap(\.transcriptIDs)
        let members = Set(ids)
        let rows = meeting.transcripts.filter { members.contains($0.id) }
        guard !rows.isEmpty, rows.count == ids.count, rows.allSatisfy({
            $0.isFinal && $0.speakerID == candidate.speakerID && $0.attributionStatus != .manuallyAssigned &&
            $0.attributionStatus != .overlapping && $0.sourceEvidence != .possibleEcho
        }) else { return false }
        guard let group = voiceGroups(extended: candidate.extended).first(where: { $0.id == candidate.speakerID }) else { return false }
        let windows = candidate.extended ? group.reviewWindows : group.automatic
        guard candidate.matches.allSatisfy(windows.contains) else { return false }
        if wholeGroup { return renameSpeaker(candidate.speakerID, to: name) }
        return saveVoiceName(name, ids: ids)
    }

    static func voiceTrack(for source: TranscriptAudioSource, meeting: MeetingRecord) -> AudioTrack {
        guard meeting.mode == .online else { return .master }
        switch source {
        case .microphone: return .microphone
        case .system: return .system
        default: return .master
        }
    }

    // Only this explicit confirmation path applies an identity suggestion.
    private func confirmVoiceprintName(_ name: String, for target: MeetingTranscriptEditTarget) -> Bool {
        saveVoiceName(name, ids: target.transcriptIDs)
    }

    private func saveVoiceName(_ name: String, ids: [UUID]) -> Bool {
        do {
            let meeting = try repository.meeting(id: meetingID)
            let people = MeetingSpeakerIdentities(meeting: meeting)
            let selected = Set(ids)
            let rows = meeting.transcripts.filter { selected.contains($0.id) }
            let existingID = people.id(forName: name)
            if let existingID, !ids.isEmpty, rows.count == ids.count, rows.allSatisfy({
                $0.isFinal && $0.speakerID.map(people.representative) == existingID &&
                    ($0.attributionStatus == .attributed || $0.attributionStatus == .manuallyAssigned)
            }) { return true }
            try repository.assignSpeaker(meetingID: meetingID, transcriptIDs: ids,
                speakerID: existingID, createNew: existingID == nil, displayName: existingID == nil ? name : nil)
            load()
            return true
        } catch {
            load()
            return false
        }
    }

    @discardableResult
    func assignSpeaker(to target: MeetingTranscriptEditTarget, speakerID: String?, createNew: Bool = false) -> Bool {
        speakerNameErrorMessage = nil
        do {
            try repository.assignSpeaker(meetingID: meetingID, transcriptIDs: target.transcriptIDs,
                                         speakerID: speakerID, createNew: createNew)
            load()
            return true
        } catch {
            speakerNameErrorMessage = "无法保存这段的说话人；转录可能已更新，请重新选择。原文字未改变。"
            load()
            return false
        }
    }

    // Built only when opening/refreshing the review sheet, not on every
    // keystroke or live waveform update in a long meeting.
    func speakerReviewCatalog() -> MeetingSpeakerReviewCatalog? {
        guard let meeting else { return nil }
        return MeetingSpeakerReviewCatalog.make(meeting: meeting)
    }

    var canUndoSpeakerReview: Bool {
        // Constant-time button state. Undo itself validates every row again.
        lastSpeakerBatchReceipt.map { repository.isLatestSpeakerBatch($0) } ?? false
    }

    func confirmSpeakerReview(_ rows: [SpeakerReviewRowSnapshot], speakerID: String) -> Bool {
        speakerReviewErrorMessage = nil
        do {
            lastSpeakerBatchReceipt = try repository.assignSpeakerBatch(meetingID: meetingID, preview: rows, speakerID: speakerID)
            load()
            return true
        } catch {
            speakerReviewErrorMessage = "未应用：所选片段已变化或保存失败。请刷新预览再选择，原文字与其他标注不受影响。"
            load()
            return false
        }
    }

    func undoSpeakerReview() -> Bool {
        speakerReviewErrorMessage = nil
        guard let receipt = lastSpeakerBatchReceipt else { return false }
        do {
            try repository.undoSpeakerBatch(receipt)
            lastSpeakerBatchReceipt = nil
            load()
            return true
        } catch {
            speakerReviewErrorMessage = "无法撤销：这些片段随后已有新标注或保存失败。不会覆盖后来的修改。"
            load()
            return false
        }
    }

    func dismissSpeakerReviewError() { speakerReviewErrorMessage = nil }

    func transcriptDraftText(
        for entry: CanonicalTranscriptEntry
    ) -> String {
        transcriptDraftText(for: MeetingTranscriptEditTarget(entry: entry))
    }

    func transcriptDraftText(
        for target: MeetingTranscriptEditTarget
    ) -> String {
        pendingTranscriptDraftsByIdentity[target.draftIdentity]?
            .draft.text ?? target.originalText
    }

    func transcriptDraftToken(
        for target: MeetingTranscriptEditTarget
    ) -> UUID? {
        pendingTranscriptDraftsByIdentity[target.draftIdentity]?.token
    }

    func updateTranscriptDraft(
        _ text: String,
        for entry: CanonicalTranscriptEntry
    ) {
        updateTranscriptDraft(
            text,
            for: MeetingTranscriptEditTarget(entry: entry)
        )
    }

    func updateTranscriptDraft(
        _ text: String,
        for target: MeetingTranscriptEditTarget
    ) {
        let identity = target.draftIdentity
        if text == target.originalText,
           text == persistedTranscriptText(for: target) {
            removeTranscriptDraft(identity: identity)
        } else if let existing = pendingTranscriptDraftsByIdentity[identity] {
            pendingTranscriptDraftsByIdentity[identity] = PendingTranscriptDraft(
                draft: MeetingTranscriptEditDraft(
                    target: existing.draft.target,
                    text: text
                ),
                token: UUID()
            )
        } else {
            pendingTranscriptDraftsByIdentity[identity] = PendingTranscriptDraft(
                draft: MeetingTranscriptEditDraft(
                    target: target,
                    text: text
                ),
                token: UUID()
            )
            pendingTranscriptDraftOrder.append(identity)
            advanceDraftBoundaryRevision()
        }
        reschedulePendingEdits()
    }

    private func persistedTranscriptText(for target: MeetingTranscriptEditTarget) -> String {
        // Undo can reach an old binding after autosave but before its target is
        // refreshed. Returning to that target's text is then a new saved edit,
        // not cancellation of an unsaved draft. Only look up this rare path.
        timelineProjection.visibleTurns.first {
            guard $0.source == target.source else { return false }
            if let correctionID = target.correctionID {
                // Finalization can rebind transcript IDs without replacing
                // the manual correction that owns the editor's undo history.
                return $0.correctionID == correctionID
            }
            return $0.transcriptIDs == target.transcriptIDs
        }?.text ?? target.originalText
    }

    func noteDraftText(for note: MeetingNoteDisplayItem) -> String {
        pendingNoteDraftsByID[note.id]?
            .draft.text ?? note.text
    }

    func noteDraftToken(forID id: UUID) -> UUID? {
        pendingNoteDraftsByID[id]?.token
    }

    func updateNoteDraft(
        _ text: String,
        for note: MeetingNoteDisplayItem
    ) {
        timelineErrorMessage = nil
        if text == note.text {
            removeNoteDraft(id: note.id)
        } else if let existing = pendingNoteDraftsByID[note.id] {
            pendingNoteDraftsByID[note.id] = PendingNoteDraft(
                draft: MeetingNoteEditDraft(
                    target: existing.draft.target,
                    text: text
                ),
                token: UUID()
            )
        } else {
            pendingNoteDraftsByID[note.id] = PendingNoteDraft(
                draft: MeetingNoteEditDraft(target: note, text: text),
                token: UUID()
            )
            pendingNoteDraftOrder.append(note.id)
            advanceDraftBoundaryRevision()
        }
        reschedulePendingEdits()
    }

    func deleteNote(_ note: MeetingNoteDisplayItem) -> Bool {
        let pending = pendingNoteDraftsByID[note.id]
        let pendingOrderIndex = pendingNoteDraftOrder.firstIndex(of: note.id)
        removeNoteDraft(id: note.id)
        reschedulePendingEdits()
        timelineErrorMessage = nil
        do {
            try repository.deleteNote(meetingID: meetingID, id: note.id)
            load()
            return true
        } catch {
            if let pending {
                pendingNoteDraftsByID[note.id] = pending
                pendingNoteDraftOrder.insert(
                    note.id,
                    at: min(
                        pendingOrderIndex ?? pendingNoteDraftOrder.endIndex,
                        pendingNoteDraftOrder.endIndex
                    )
                )
                advanceDraftBoundaryRevision()
            }
            reschedulePendingEdits()
            timelineErrorMessage = "无法删除笔记，请稍后重试。"
            return false
        }
    }

    func screenshotPreviewURL(
        for screenshot: MeetingScreenshotDisplayItem
    ) async -> URL? {
        guard let fileStore else {
            timelineErrorMessage = "无法打开截图。"
            return nil
        }
        do {
            let url = try await fileStore.resolveScreenshotURL(
                meetingID: meetingID,
                relativePath: screenshot.relativePath
            )
            timelineErrorMessage = nil
            return url
        } catch {
            timelineErrorMessage = "无法打开截图。"
            return nil
        }
    }

    func deleteScreenshot(
        _ screenshot: MeetingScreenshotDisplayItem
    ) async -> Bool {
        guard let fileStore else {
            timelineErrorMessage = "无法删除截图，请稍后重试。"
            return false
        }
        timelineErrorMessage = nil

        let staged: StagedScreenshotDeletion
        do {
            staged = try await fileStore.stageScreenshotDeletion(
                meetingID: meetingID,
                relativePath: screenshot.relativePath
            )
        } catch {
            timelineErrorMessage = "无法删除截图，请稍后重试。"
            return false
        }

        do {
            try repository.deleteScreenshot(
                meetingID: meetingID,
                id: screenshot.id
            )
        } catch {
            do {
                try await fileStore.rollbackScreenshotDeletion(staged)
            } catch {
                timelineErrorMessage = "截图文件恢复失败，请保留当前会议并重试。"
                return false
            }
            timelineErrorMessage = "无法删除截图，请稍后重试。"
            return false
        }

        do {
            try await fileStore.commitScreenshotDeletion(staged)
        } catch {
            timelineErrorMessage = "截图记录已删除，但本地文件清理失败。"
        }
        load()
        return true
    }

    func dismissTimelineError() {
        timelineErrorMessage = nil
    }

    func updateSummaryDraft(_ value: GeneratedMeetingSummary) {
        summaryDraft = value
        if value == persistedSummaryValue {
            summaryDraftToken = nil
        } else {
            summaryDraftToken = UUID()
        }
        reschedulePendingEdits()
    }

    func updateDetailedMinutesDraft(_ value: GeneratedDetailedMinutes) {
        detailedMinutesDraft = value
        if value == persistedDetailedMinutesValue {
            detailedMinutesDraftToken = nil
        } else {
            detailedMinutesDraftToken = UUID()
        }
        reschedulePendingEdits()
    }

    func documentDraftText(
        field: MeetingEditableDocumentField
    ) -> String? {
        switch field {
        case .summaryOverview:
            summaryDraft?.overview
        case let .summaryKeyPoint(index):
            summaryDraft?.keyPoints[safe: index]
        case let .summaryDecision(index):
            summaryDraft?.decisions[safe: index]
        case let .summaryActionTask(index):
            summaryDraft?.actionItems[safe: index]?.task
        case let .summaryActionOwner(index):
            summaryDraft?.actionItems[safe: index]?.owner
        case .detailedMinutesOverview:
            detailedMinutesDraft?.overview
        case let .detailedMinutesSectionTitle(index):
            detailedMinutesDraft?.sections[safe: index]?.title
        case let .detailedMinutesSectionSpeaker(section, speaker):
            detailedMinutesDraft?.sections[safe: section]?
                .speakers[safe: speaker]
        case let .detailedMinutesSectionContent(index):
            detailedMinutesDraft?.sections[safe: index]?.content
        case let .detailedMinutesDecision(index):
            detailedMinutesDraft?.decisions[safe: index]
        case let .detailedMinutesActionTask(index):
            detailedMinutesDraft?.actionItems[safe: index]?.task
        case let .detailedMinutesActionOwner(index):
            detailedMinutesDraft?.actionItems[safe: index]?.owner
        case let .detailedMinutesOpenQuestion(index):
            detailedMinutesDraft?.openQuestions[safe: index]
        }
    }

    @discardableResult
    func updateDocumentDraftText(
        _ text: String,
        field: MeetingEditableDocumentField
    ) -> Bool {
        switch field {
        case .summaryOverview:
            guard let summaryDraft else { return false }
            updateSummaryDraft(
                summaryDraft.replacing(overview: text)
            )
        case let .summaryKeyPoint(index):
            guard let summaryDraft,
                  let keyPoints = summaryDraft.keyPoints.replacing(
                      at: index,
                      with: text
                  ) else { return false }
            updateSummaryDraft(summaryDraft.replacing(keyPoints: keyPoints))
        case let .summaryDecision(index):
            guard let summaryDraft,
                  let decisions = summaryDraft.decisions.replacing(
                      at: index,
                      with: text
                  ) else { return false }
            updateSummaryDraft(summaryDraft.replacing(decisions: decisions))
        case let .summaryActionTask(index):
            guard let summaryDraft,
                  let actionItems = summaryDraft.actionItems.replacingAction(
                      at: index,
                      task: text
                  ) else { return false }
            updateSummaryDraft(
                summaryDraft.replacing(actionItems: actionItems)
            )
        case let .summaryActionOwner(index):
            guard let summaryDraft,
                  let actionItems = summaryDraft.actionItems.replacingAction(
                      at: index,
                      owner: text
                  ) else { return false }
            updateSummaryDraft(
                summaryDraft.replacing(actionItems: actionItems)
            )
        case .detailedMinutesOverview:
            guard let detailedMinutesDraft else { return false }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(overview: text)
            )
        case let .detailedMinutesSectionTitle(index):
            guard let detailedMinutesDraft,
                  let sections = detailedMinutesDraft.sections
                    .replacingSection(at: index, title: text) else {
                return false
            }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(sections: sections)
            )
        case let .detailedMinutesSectionSpeaker(section, speaker):
            guard let detailedMinutesDraft,
                  let sections = detailedMinutesDraft.sections
                    .replacingSectionSpeaker(
                        section: section,
                        speaker: speaker,
                        with: text
                    ) else { return false }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(sections: sections)
            )
        case let .detailedMinutesSectionContent(index):
            guard let detailedMinutesDraft,
                  let sections = detailedMinutesDraft.sections
                    .replacingSection(at: index, content: text) else {
                return false
            }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(sections: sections)
            )
        case let .detailedMinutesDecision(index):
            guard let detailedMinutesDraft,
                  let decisions = detailedMinutesDraft.decisions.replacing(
                      at: index,
                      with: text
                  ) else { return false }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(decisions: decisions)
            )
        case let .detailedMinutesActionTask(index):
            guard let detailedMinutesDraft,
                  let actionItems = detailedMinutesDraft.actionItems
                    .replacingAction(at: index, task: text) else {
                return false
            }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(actionItems: actionItems)
            )
        case let .detailedMinutesActionOwner(index):
            guard let detailedMinutesDraft,
                  let actionItems = detailedMinutesDraft.actionItems
                    .replacingAction(at: index, owner: text) else {
                return false
            }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(actionItems: actionItems)
            )
        case let .detailedMinutesOpenQuestion(index):
            guard let detailedMinutesDraft,
                  let openQuestions = detailedMinutesDraft.openQuestions
                    .replacing(at: index, with: text) else {
                return false
            }
            updateDetailedMinutesDraft(
                detailedMinutesDraft.replacing(openQuestions: openQuestions)
            )
        }
        return true
    }

    func prepareExactReplacement(
        searchText: String,
        replacementText: String
    ) async {
        replacementErrorMessage = nil
        if hasPendingEdits {
            await flushEdits()
            guard !hasPendingEdits else {
                replacementPreview = nil
                replacementErrorMessage =
                    "本地修改尚未安全保存，请重试后再替换。"
                return
            }
        }
        do {
            replacementPreview = try exactReplacement.preview(
                meetingID: meetingID,
                old: searchText,
                new: replacementText
            )
        } catch {
            replacementPreview = nil
            replacementErrorMessage = Self.replacementMessage(for: error)
        }
    }

    func cancelExactReplacement() {
        replacementPreview = nil
        replacementErrorMessage = nil
    }

    @discardableResult
    func confirmExactReplacement() async -> Bool {
        guard let confirmedPreview = replacementPreview,
              confirmedPreview.totalMatches > 0 else {
            return false
        }
        do {
            _ = try exactReplacement.apply(confirmedPreview)
            replacementPreview = nil
            replacementErrorMessage = nil
            load()
            return true
        } catch let error as MeetingExactReplacementError {
            switch error {
            case .stalePreview:
                do {
                    replacementPreview = try exactReplacement.preview(
                        meetingID: meetingID,
                        old: confirmedPreview.searchText,
                        new: confirmedPreview.replacementText
                    )
                    replacementErrorMessage =
                        "会议内容已变化，请确认更新后的替换范围。"
                } catch {
                    replacementPreview = nil
                    replacementErrorMessage = Self.replacementMessage(
                        for: error
                    )
                }
            default:
                replacementErrorMessage = Self.replacementMessage(for: error)
            }
            return false
        } catch {
            replacementErrorMessage = Self.replacementMessage(for: error)
            return false
        }
    }

    func flushEdits() async {
        await editAutosaver.flush()
    }

    func retrySavingEdits() async {
        await editAutosaver.retry()
    }

    var speakerProcessingStatusMessage: String? {
        if isRetryingSpeakerDiarization {
            return "正在重新分离说话人…"
        }
        if isInterruptedSpeakerDiarizationRetry {
            return nil
        }
        if speakerProcessingState == .pending,
           meeting?.state == .recording || meeting?.state == .paused {
            return "录制中自动分批标注说话人，结束后校准…"
        }
        return switch speakerProcessingState {
        case .pending:
            "正在准备说话人区分…"
        case .processing:
            "正在区分不同说话人…"
        case .notRequested, .completed, .degraded:
            nil
        }
    }

    var speakerProcessingWarningMessage: String? {
        guard (speakerProcessingState == .degraded
                || isInterruptedSpeakerDiarizationRetry),
              speakerProcessingWarningKey
                != dismissedSpeakerProcessingWarningKey else {
            return nil
        }
        let errorCode = meeting?.speakerProcessingErrorCode
        if errorCode == "speaker_live_preview_failed" {
            return "实时说话人标记暂不可用，录音与转录会继续，结束后再分离。"
        }
        if errorCode == SpeakerDiarizationRetryUseCase.sourceUnavailableCode {
            if meeting?.mode == .online {
                return "原始分轨录音仍可用于重建，请重新分离说话人。"
            }
            return "该会议缺少可用录音，无法重新分离说话人。"
        }
        if errorCode == SpeakerDiarizationRetryUseCase
            .transcriptUnavailableCode {
            if meeting?.mode == .online {
                return "没有现成转录，可从原始分轨重新生成并分离说话人。"
            }
            return "该会议没有可用的最终转录，无法重新分离说话人。"
        }
        if isInterruptedSpeakerDiarizationRetry {
            return "上次说话人分离被中断，可重新尝试。"
        }
        if errorCode == SpeakerAwareTranscriptFinalizer
            .diarizationModelPreparationFailedCode {
            return "说话人模型未准备好，请检查网络后重试。"
        }
        if errorCode == SpeakerAwareTranscriptFinalizer
            .diarizationInvalidSourceCode {
            return "录音源不可用或已损坏，无法区分说话人。"
        }
        if errorCode == SpeakerAwareTranscriptFinalizer
            .diarizationTimelineAssemblyFailedCode {
            return "录音时间轴无法组装，请稍后重试。"
        }
        if errorCode == SpeakerAwareTranscriptFinalizer
            .diarizationConversionFailedCode {
            return "录音转换失败，请稍后重试。"
        }
        if errorCode == SpeakerAwareTranscriptFinalizer
            .diarizationInferenceFailedCode {
            return "说话人识别运行失败，请稍后重试。"
        }
        if errorCode == SpeakerAwareTranscriptFinalizer
            .diarizationResultValidationFailedCode {
            return "说话人识别结果无效，请稍后重试。"
        }
        if errorCode == SpeakerDiarizationRetryUseCase.cancelledCode {
            return "说话人分离已取消，原有转录已保留。"
        }
        if errorCode == SpeakerDiarizationRetryUseCase.speakerCountMismatchCode {
            return "识别到的说话人数与指定人数不一致，已自动标注最可能的说话人；如有错误，可点击标签修改。"
        }
        if errorCode?.hasPrefix("source_track_") == true {
            return "部分分轨处理失败，已使用可用录音和转录，不影响播放、总结与同步。"
        }
        if errorCode?.hasPrefix("speaker_diarization_") == true {
            return "说话人区分未完成，已保留可用转录，不影响播放、总结与同步。"
        }
        if errorCode == "speaker_transcript_replacement_failed" {
            return "说话人标记未能保存，已保留普通转录，不影响播放、总结与同步。"
        }
        return "说话人处理未完成，已使用普通转录，不影响播放、总结与同步。"
    }

    var shouldShowSpeakerDiarizationRetryAction: Bool {
        guard speakerDiarizationRetryer != nil, meeting?.audioRemoved != true,
              meeting?.state.allowsInterruptedSpeakerDiarizationRetryRecovery == true,
              !isRetryingSpeakerDiarization else {
            return false
        }
        let errorCode = meeting?.speakerProcessingErrorCode
        if errorCode == SpeakerDiarizationRetryUseCase
            .sourceUnavailableCode
            || errorCode == SpeakerDiarizationRetryUseCase
                .transcriptUnavailableCode {
            return meeting?.mode == .online
                && speakerProcessingState == .degraded
        }
        return speakerProcessingState == .degraded
            || isInterruptedSpeakerDiarizationRetry
    }

    var canRetrySpeakerDiarization: Bool {
        (shouldShowSpeakerDiarizationRetryAction || canRecalibrateCompletedSpeakers)
            && !isPerforming
            && !isRenaming
            && documentOperation == .idle
    }

    var canRecalibrateCompletedSpeakers: Bool {
        speakerDiarizationRetryer != nil && meeting?.audioRemoved != true
            && meeting?.state.allowsInterruptedSpeakerDiarizationRetryRecovery == true
            && speakerProcessingState == .completed
            && !isRetryingSpeakerDiarization
    }

    var speakerCountLabel: String { meeting?.speakerCountConstraint.label ?? "自动判断" }

    func load() {
        do {
            let loadedMeeting = try repository.meeting(id: meetingID)
            if documentOperation == .idle && !isPerforming {
                do {
                    try documentManager?.recoverInterruptedWork(for: loadedMeeting)
                    documentRecoveryFailed = false
                } catch {
                    // A storage error must not hide a readable meeting or turn
                    // the temporary "generating" label into a permanent lock.
                    documentRecoveryFailed = true
                }
            }
            let loadedSignature = MeetingDetailLoadedSignature(
                meeting: loadedMeeting
            )
            guard meeting == nil
                || loadedSignature != lastLoadedMeetingSignature else {
                return
            }
            meeting = loadedMeeting
            lastLoadedMeetingSignature = loadedSignature
            reconcilePendingTranscriptDrafts()
            reconcilePendingNoteDrafts()
            synchronizeCleanDocumentDrafts()
            refreshTimelineProjection()
        } catch {
            meeting = nil
            lastLoadedMeetingSignature = nil
            canonicalProjection = nil
            liveRawEntries = nil
            voiceInputCache = nil
            voiceGroupCache = nil
            timelineProjection = .empty
            errorMessage = "无法加载会议详情。"
        }
    }

    func refreshWhileRecording(
        interval: Duration = .milliseconds(400),
        sleep: @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) async {
        load()
        // Finalization changes endedAt and replaces the SwiftUI playback task.
        // Publish the final persisted snapshot even if that cancels this poll.
        defer { load() }
        while !Task.isCancelled, isRecordingActive {
            do {
                try await sleep(interval)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            load()
        }
    }

    func performPrimaryAction() async {
        guard primaryAction.isEnabled,
              !isPerforming,
              !isRenaming,
              !isRetryingSpeakerDiarization,
              documentOperation == .idle else {
            return
        }
        isPerforming = true
        operationState = meeting?.state
        errorMessage = nil
        defer {
            isPerforming = false
            operationState = nil
        }

        do {
            try await action.execute(meetingID: meetingID) { [weak self] state in
                self?.operationState = state
            }
        } catch {
            errorMessage = Self.message(for: error)
        }
        load()
    }

    func dismissError() {
        errorMessage = nil
    }

    func rename(to title: String) async -> Bool {
        guard !isRenaming,
              !isPerforming,
              !isRetryingSpeakerDiarization,
              documentOperation == .idle else { return false }
        isRenaming = true
        renameErrorMessage = nil
        defer { isRenaming = false }

        do {
            try await titleUpdater.updateTitle(
                meetingID: meetingID,
                title: title
            )
            load()
            return true
        } catch is CancellationError {
            return false
        } catch let error as MeetingTitleUpdateError {
            renameErrorMessage = error.userMessage
            return false
        } catch {
            renameErrorMessage = "无法重命名会议，请稍后重试。"
            return false
        }
    }

    func dismissRenameError() {
        renameErrorMessage = nil
    }

    func dismissSpeakerProcessingWarning() {
        dismissedSpeakerProcessingWarningKey = speakerProcessingWarningKey
    }

    func retrySpeakerDiarization(speakerCount: SpeakerCountConstraint? = nil) async {
        guard canRetrySpeakerDiarization,
              let speakerDiarizationRetryer else {
            return
        }
        cancelVoicePreparation()
        isRetryingSpeakerDiarization = true
        speakerDiarizationRetryErrorMessage = nil
        dismissedSpeakerProcessingWarningKey = nil
        defer { isRetryingSpeakerDiarization = false }

        do {
            if let speakerCount {
                try await speakerDiarizationRetryer.retry(meetingID: meetingID, speakerCount: speakerCount)
            } else {
                try await speakerDiarizationRetryer.retry(meetingID: meetingID)
            }
        } catch is CancellationError {
            // Cancellation is reflected by the persisted speaker state.
        } catch let error as SpeakerDiarizationRetryError {
            speakerDiarizationRetryErrorMessage = Self.retryMessage(for: error)
        } catch {
            speakerDiarizationRetryErrorMessage =
                "说话人分离重试失败，原有转录已保留。"
        }
        load()
        prepareMeetingVoices()
    }

    // AppContainer retains this model across navigation; the view must not
    // cancel a long-running local operation merely because it disappears.
    func startSpeakerDiarizationRetry(speakerCount: SpeakerCountConstraint? = nil) {
        guard speakerRetryTask == nil, canRetrySpeakerDiarization else { return }
        speakerRetryTask = Task { [weak self] in
            await self?.retrySpeakerDiarization(speakerCount: speakerCount)
            self?.speakerRetryTask = nil
        }
    }

    func cancelSpeakerDiarizationRetry() {
        speakerRetryTask?.cancel()
    }

    func waitForSpeakerDiarizationRetry() async {
        await speakerRetryTask?.value
    }

    private var isRecordingActive: Bool {
        guard let state = meeting?.state else { return false }
        // The detail opens from onMeetingCreated, before capture startup ends.
        // Keep observing until the final queued transcripts have been saved.
        return state.blocksCaptureSettingsChanges
    }

    private var persistedSummaryValue: GeneratedMeetingSummary? {
        guard let meeting,
              let summary = meeting.summary else {
            summaryBaseline = nil
            return nil
        }
        let key = MeetingDocumentBaselineKey(
            id: summary.id, contentRevision: summary.contentRevision,
            suggestedTitle: meeting.suggestedTitle ?? ""
        )
        if summaryBaseline?.key == key { return summaryBaseline?.value }
        documentBaselineDecodeCount += 1
        let value = GeneratedMeetingSummary(
            suggestedTitle: key.suggestedTitle,
            overview: summary.overview,
            keyPoints: summary.keyPoints,
            decisions: summary.decisions,
            actionItems: summary.actionItemRecords,
            bookmarkInsights: summary.bookmarkInsights
        )
        summaryBaseline = (key, value)
        return value
    }

    private var persistedDetailedMinutesValue: GeneratedDetailedMinutes? {
        guard let minutes = meeting?.detailedMinutes else {
            minutesBaseline = nil
            return nil
        }
        let key = MeetingDocumentBaselineKey(
            id: minutes.id, contentRevision: minutes.contentRevision,
            suggestedTitle: ""
        )
        if minutesBaseline?.key == key { return minutesBaseline?.value }
        documentBaselineDecodeCount += 1
        guard let sections = try? minutes.sections,
              let decisions = try? minutes.decisions,
              let actionItems = try? minutes.actionItems,
              let openQuestions = try? minutes.openQuestions else {
            minutesBaseline = (key, nil)
            return nil
        }
        let value = GeneratedDetailedMinutes(
            overview: minutes.overview,
            sections: sections,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions
        )
        minutesBaseline = (key, value)
        return value
    }

    private func synchronizeCleanDocumentDrafts() {
        if summaryDraftToken == nil {
            let persisted = persistedSummaryValue
            if summaryDraft != persisted {
                summaryDraft = persisted
            }
        }
        if detailedMinutesDraftToken == nil {
            let persisted = persistedDetailedMinutesValue
            if detailedMinutesDraft != persisted {
                detailedMinutesDraft = persisted
            }
        }
    }

    private func projectedEntries(_ meeting: MeetingRecord, key: MeetingTranscriptProjectionKey) -> [CanonicalTranscriptEntry] {
        guard meeting.endedAt == nil, key.correctionCount == 0 else {
            liveRawEntries = nil
            return MeetingDetailTranscriptProjection.entries(for: meeting)
        }
        let raw: [CanonicalTranscriptEntry]
        if let prior = canonicalProjection?.key, let prefix = liveRawEntries,
           prefix.count == prior.transcriptCount, prior.correctionCount == 0,
           key.transcriptCount - prior.transcriptCount == key.contentRevision - prior.contentRevision,
           let rows = repository.appendedRows(meetingID: meetingID, after: prior.contentRevision,
                                              through: key.contentRevision),
           rows.allSatisfy({ $0.startTime > (prefix.last?.startTime ?? -.infinity) }) {
            raw = prefix + TranscriptCorrectionResolver.resolve(transcripts: rows, corrections: [])
            liveProjectionAppendCount += 1
        } else {
            raw = TranscriptCorrectionResolver.resolve(transcripts: meeting.transcripts, corrections: [])
        }
        liveRawEntries = raw
        // Even a late piece of evidence can change an earlier inferred ID.
        return AutomaticSpeakerAttribution.complete(raw)
    }

    private func refreshTimelineProjection() {
        // A flush can persist many fields. Publish its final (or partially
        // saved) projection once, after all successful draft removals.
        guard !isPersistingEdits else { return }
        guard let meeting else {
            canonicalProjection = nil
            liveRawEntries = nil
            voiceInputCache = nil
            voiceGroupCache = nil
            if timelineProjection != .empty {
                timelineProjection = .empty
            }
            return
        }
        let version = MeetingTimelineProjectionVersion(
            contentRevision: meeting.contentRevision,
            draftBoundaryRevision: draftBoundaryRevision
        )
        let key = MeetingTranscriptProjectionKey(meetingID: meeting.id,
            contentRevision: meeting.contentRevision, transcriptCount: meeting.transcripts.count,
            correctionCount: meeting.transcriptCorrections.count)
        // Editor scope changes are not content changes. Avoid decoding hints,
        // resolving every correction and sorting a 3,000-row meeting on the
        // first keystroke in each field, or on an unrelated status refresh.
        if canonicalProjection?.key != key {
            let entries = projectedEntries(meeting, key: key)
            let names = meeting.speakerDisplayNames
            // A completed summary increments contentRevision without changing
            // the speakers. Preserve an in-flight scan and any open form.
            if canonicalProjection?.entries != entries || rosterNames != names {
                rosterNames = names
                rosterVersion += 1
                if preparingVersion != nil || preparedVersion != nil { cancelVoicePreparation() }
            }
            canonicalProjection = (key, entries)
            hasUsableTranscript = meeting.transcripts.contains {
                $0.isFinal && TranscriptTextSanitizer.nonEmpty($0.text) != nil
            } || (canonicalProjection?.entries.contains { $0.isManuallyEdited && !$0.text.isEmpty } == true)
            canonicalProjectionBuildCount += 1
        }
        let updated = timelineProjectionCache.snapshot(
            version: version,
            transcripts: canonicalProjection?.entries ?? [],
            bookmarks: meeting.bookmarks,
            notes: meeting.notes,
            screenshots: meeting.screenshots,
            customSpeakerNames: meeting.speakerDisplayNames,
            preservingDraftTargets: pendingTranscriptDraftOrder.compactMap {
                pendingTranscriptDraftsByIdentity[$0]?.draft.target
            }
        )
        if timelineProjection != updated {
            timelineProjection = updated
        }
    }

    private func reconcilePendingTranscriptDrafts() {
        guard !pendingTranscriptDraftsByIdentity.isEmpty,
              let canonical = try? repository.canonicalTranscripts(
                  meetingID: meetingID
              ) else {
            return
        }

        let correctionsByID = Dictionary(
            uniqueKeysWithValues: canonical.compactMap { entry in
                entry.isManuallyEdited ? (entry.id, entry) : nil
            }
        )
        let currentGeneratedIDs = Set(
            canonical
                .filter { !$0.isManuallyEdited }
                .flatMap(\.transcriptIDs)
        )
        var didChangeIdentity = false

        for identity in pendingTranscriptDraftOrder {
            guard let pending = pendingTranscriptDraftsByIdentity[identity]
            else {
                continue
            }
            let target = pending.draft.target
            let currentEntry: CanonicalTranscriptEntry?
            if let correctionID = target.correctionID {
                currentEntry = correctionsByID[correctionID]
            } else {
                if !target.transcriptIDs.isEmpty,
                   target.transcriptIDs.allSatisfy(
                       currentGeneratedIDs.contains
                   ) {
                    // A displayed turn can own multiple generated rows. Keep
                    // that exact editing scope while every row still exists;
                    // selecting only its first canonical entry would persist
                    // the combined draft over one row and duplicate the rest.
                    continue
                }
                currentEntry = try? repository
                    .reconciledTranscriptCorrectionTarget(
                        meetingID: meetingID,
                        transcriptIDs: target.transcriptIDs,
                        anchorStartTime: target.anchorStartTime,
                        anchorEndTime: target.anchorEndTime,
                        source: target.source
                    )
            }
            guard let currentEntry else { continue }
            let refreshedTarget = MeetingTranscriptEditTarget(
                entry: currentEntry
            )
            let refreshed = PendingTranscriptDraft(
                draft: MeetingTranscriptEditDraft(
                    target: refreshedTarget,
                    text: pending.draft.text
                ),
                token: pending.token
            )
            let refreshedIdentity = refreshedTarget.draftIdentity
            if refreshedIdentity == identity {
                pendingTranscriptDraftsByIdentity[identity] = refreshed
                continue
            }

            pendingTranscriptDraftsByIdentity.removeValue(forKey: identity)
            if pendingTranscriptDraftsByIdentity[refreshedIdentity] == nil,
               let orderIndex = pendingTranscriptDraftOrder.firstIndex(
                   of: identity
               ) {
                pendingTranscriptDraftsByIdentity[refreshedIdentity] = refreshed
                pendingTranscriptDraftOrder[orderIndex] = refreshedIdentity
            } else {
                pendingTranscriptDraftOrder.removeAll { $0 == identity }
            }
            didChangeIdentity = true
        }

        if didChangeIdentity {
            advanceDraftBoundaryRevision()
        }
    }

    private func reconcilePendingNoteDrafts() {
        guard !pendingNoteDraftsByID.isEmpty,
              let notes = try? repository.notes(meetingID: meetingID) else {
            return
        }
        let notesByID = Dictionary(uniqueKeysWithValues: notes.map {
            ($0.id, MeetingNoteDisplayItem(record: $0))
        })
        var removedMissingDraft = false
        for id in pendingNoteDraftOrder {
            guard let pending = pendingNoteDraftsByID[id] else { continue }
            guard let current = notesByID[id] else {
                pendingNoteDraftsByID.removeValue(forKey: id)
                removedMissingDraft = true
                continue
            }
            pendingNoteDraftsByID[id] = PendingNoteDraft(
                draft: MeetingNoteEditDraft(
                    target: current,
                    text: pending.draft.text
                ),
                token: pending.token
            )
        }
        if removedMissingDraft {
            pendingNoteDraftOrder.removeAll {
                pendingNoteDraftsByID[$0] == nil
            }
            advanceDraftBoundaryRevision()
        }
    }

    @discardableResult
    private func removeTranscriptDraft(
        identity: MeetingTranscriptDraftIdentity
    ) -> PendingTranscriptDraft? {
        guard let removed = pendingTranscriptDraftsByIdentity.removeValue(
            forKey: identity
        ) else {
            return nil
        }
        pendingTranscriptDraftOrder.removeAll { $0 == identity }
        advanceDraftBoundaryRevision()
        return removed
    }

    @discardableResult
    private func removeNoteDraft(id: UUID) -> PendingNoteDraft? {
        guard let removed = pendingNoteDraftsByID.removeValue(forKey: id)
        else {
            return nil
        }
        pendingNoteDraftOrder.removeAll { $0 == id }
        advanceDraftBoundaryRevision()
        return removed
    }

    private func advanceDraftBoundaryRevision() {
        draftBoundaryRevision &+= 1
        refreshTimelineProjection()
    }

    private func reschedulePendingEdits() {
        guard hasPendingEdits else {
            editAutosaver.cancel()
            return
        }
        editAutosaver.schedule { [weak self] in
            try self?.persistPendingEdits()
        }
    }

    private func persistPendingEdits() throws {
        isPersistingEdits = true
        defer {
            isPersistingEdits = false
            if let loadedMeeting = try? repository.meeting(id: meetingID) {
                meeting = loadedMeeting
                lastLoadedMeetingSignature = MeetingDetailLoadedSignature(
                    meeting: loadedMeeting
                )
            }
            synchronizeCleanDocumentDrafts()
            refreshTimelineProjection()
        }
        let transcriptSnapshots = pendingTranscriptDraftOrder.compactMap {
            pendingTranscriptDraftsByIdentity[$0]
        }
        let noteSnapshots = pendingNoteDraftOrder.compactMap {
            pendingNoteDraftsByID[$0]
        }
        let summarySnapshot = summaryDraftToken.flatMap { token in
            summaryDraft.map { (token: token, value: $0) }
        }
        let detailedMinutesSnapshot = detailedMinutesDraftToken.flatMap {
            token in
            detailedMinutesDraft.map { (token: token, value: $0) }
        }

        for snapshot in transcriptSnapshots {
            let target = snapshot.draft.target
            let identity = target.draftIdentity
            guard pendingTranscriptDraftsByIdentity[identity]?.token
                    == snapshot.token else {
                continue
            }
            if let correctionID = target.correctionID {
                try repository.updateTranscriptCorrection(
                    meetingID: meetingID,
                    correctionID: correctionID,
                    replacementText: snapshot.draft.text
                )
            } else {
                try repository.saveTranscriptCorrection(
                    meetingID: meetingID,
                    transcriptIDs: target.transcriptIDs,
                    anchorStartTime: target.anchorStartTime,
                    anchorEndTime: target.anchorEndTime,
                    source: target.source,
                    originalText: target.originalText,
                    replacementText: snapshot.draft.text
                )
            }
            if pendingTranscriptDraftsByIdentity[identity]?.token
                == snapshot.token {
                removeTranscriptDraft(identity: identity)
            }
        }

        for snapshot in noteSnapshots {
            let target = snapshot.draft.target
            guard pendingNoteDraftsByID[target.id]?.token == snapshot.token
            else {
                continue
            }
            try repository.upsertNote(
                meetingID: meetingID,
                id: target.id,
                timestamp: target.timestamp,
                text: snapshot.draft.text,
                sequenceIndex: target.sequenceIndex
            )
            if pendingNoteDraftsByID[target.id]?.token == snapshot.token {
                removeNoteDraft(id: target.id)
            }
        }

        if let summarySnapshot,
           summaryDraftToken == summarySnapshot.token {
            try repository.updateSummaryManually(
                meetingID: meetingID,
                value: summarySnapshot.value
            )
            if summaryDraftToken == summarySnapshot.token {
                summaryDraftToken = nil
            }
        }

        if let detailedMinutesSnapshot,
           detailedMinutesDraftToken == detailedMinutesSnapshot.token {
            try repository.updateDetailedMinutesManually(
                meetingID: meetingID,
                value: detailedMinutesSnapshot.value
            )
            if detailedMinutesDraftToken == detailedMinutesSnapshot.token {
                detailedMinutesDraftToken = nil
            }
        }

    }

    private struct PendingTranscriptDraft {
        let draft: MeetingTranscriptEditDraft
        let token: UUID
    }

    private struct PendingNoteDraft {
        let draft: MeetingNoteEditDraft
        let token: UUID
    }

    private var canStartDocumentOperation: Bool {
        documentOperation == .idle
            && !isPerforming
            && !isRenaming
            && !isRetryingSpeakerDiarization
    }

    private var hasSelectedDocument: Bool {
        switch selectedDocumentKind {
        case .summary:
            meeting?.summary != nil
        case .detailedMinutes:
            meeting?.detailedMinutes != nil
        }
    }

    private var hasAnyLocalDocument: Bool {
        meeting?.summary != nil || meeting?.detailedMinutes != nil
    }

    private func setDocumentErrorMessage(
        _ message: String?,
        for kind: MeetingDocumentKind
    ) {
        switch kind {
        case .summary:
            summaryDocumentErrorMessage = message
        case .detailedMinutes:
            detailedMinutesDocumentErrorMessage = message
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? URLError)?.code == .cancelled
    }

    private static func replacementMessage(for error: Error) -> String {
        switch error as? MeetingExactReplacementError {
        case .emptySearchText:
            "请输入要替换的文字。"
        case .identicalSearchAndReplacement:
            "新旧文字相同，无需替换。"
        case .stalePreview:
            "会议内容已变化，请重新预览替换范围。"
        case .invalidStructuredField:
            "会议内容无法安全替换，请重试。"
        case nil:
            "无法替换本会议文字，请重试。"
        }
    }

    private static func documentMessage(for error: Error, provider: String = "所选服务") -> String {
        switch error as? MeetingDocumentsError {
        case .noFinalTranscript:
            "没有可用的最终转录，暂时无法生成。"
        case .missingDeepSeekCredential:
            "DeepSeek 缺少 API Key。请在设置里保存密钥，或直接选择 Codex 后重新生成。"
        case .missingNotionCredential:
            "内容已保存在本机。请在设置中保存 Notion Token 后重试同步。"
        case .invalidNotionPageURL:
            "内容已保存在本机。请在设置中填写有效的 Notion 父页面链接。"
        case .missingLocalDocument:
            "找不到本地内容，请重新生成。"
        case .invalidGeneratedDocument, .generationFailed:
            "\(provider) 生成失败，原有内容仍保存在本机，请稍后重试。"
        case .archiveFailed:
            "Notion 同步失败，新内容已保存在本机，可直接重试同步。"
        case .localPersistenceFailed:
            "无法保存本地内容，请检查磁盘空间后重试。"
        case .operationInProgress:
            "会议正在处理中，请稍候。"
        case .invalidState:
            "当前会议状态不能执行该操作。"
        case nil:
            "操作失败，请稍后重试。"
        }
    }

    private var isInterruptedSpeakerDiarizationRetry: Bool {
        speakerProcessingState == .processing
            && meeting?.state
                .allowsInterruptedSpeakerDiarizationRetryRecovery == true
            && !isRetryingSpeakerDiarization
    }

    private var speakerProcessingWarningKey: String {
        meeting?.speakerProcessingErrorCode ?? "speaker_processing_unknown"
    }

    private static func message(for error: Error) -> String {
        switch error as? SummarizeAndArchiveError {
        case .noFinalTranscript:
            "没有可用的最终转录，暂时无法总结。"
        case .missingDeepSeekCredential:
            "请先在设置中保存 DeepSeek API Key。"
        case .missingNotionCredential:
            "总结已保存在本机。请在设置中保存 Notion Token 后重试同步。"
        case .invalidNotionPageURL:
            "总结已保存在本机。请在设置中填写有效的 Notion 父页面链接。"
        case .summaryFailed:
            "DeepSeek 总结失败，会议记录仍保存在本机，请稍后重试。"
        case .archiveFailed:
            "Notion 同步失败，可直接重试，不会再次生成总结。"
        case .localPersistenceFailed:
            "无法保存本地总结，请检查磁盘空间后重试。"
        case .operationInProgress:
            "会议正在处理中，请稍候。"
        case .missingLocalSummary:
            "找不到本地总结，请重新生成。"
        case .invalidState:
            "当前会议状态不能执行该操作。"
        case nil:
            "操作失败，请稍后重试。"
        }
    }

    private static func retryMessage(
        for error: SpeakerDiarizationRetryError
    ) -> String? {
        switch error {
        case .operationInProgress:
            "会议正在处理中，请稍候。"
        case .invalidState:
            "当前状态不能重新分离说话人。"
        case .noFinalTranscript:
            "没有可用的最终转录，无法重新分离说话人。"
        case .sourceUnavailable:
            nil
        case .failed:
            nil
        }
    }
}

private extension Collection {
    subscript(safe offset: Int) -> Element? {
        guard offset >= 0,
              let index = index(startIndex, offsetBy: offset, limitedBy: endIndex),
              index != endIndex else {
            return nil
        }
        return self[index]
    }
}

private extension Array {
    func replacing(at index: Int, with value: Element) -> [Element]? {
        guard indices.contains(index) else { return nil }
        var copy = self
        copy[index] = value
        return copy
    }
}

private extension GeneratedMeetingSummary {
    func replacing(overview: String) -> GeneratedMeetingSummary {
        GeneratedMeetingSummary(
            suggestedTitle: suggestedTitle,
            overview: overview,
            keyPoints: keyPoints,
            decisions: decisions,
            actionItems: actionItems,
            bookmarkInsights: bookmarkInsights
        )
    }

    func replacing(keyPoints: [String]) -> GeneratedMeetingSummary {
        GeneratedMeetingSummary(
            suggestedTitle: suggestedTitle,
            overview: overview,
            keyPoints: keyPoints,
            decisions: decisions,
            actionItems: actionItems,
            bookmarkInsights: bookmarkInsights
        )
    }

    func replacing(decisions: [String]) -> GeneratedMeetingSummary {
        GeneratedMeetingSummary(
            suggestedTitle: suggestedTitle,
            overview: overview,
            keyPoints: keyPoints,
            decisions: decisions,
            actionItems: actionItems,
            bookmarkInsights: bookmarkInsights
        )
    }

    func replacing(actionItems: [ActionItem]) -> GeneratedMeetingSummary {
        GeneratedMeetingSummary(
            suggestedTitle: suggestedTitle,
            overview: overview,
            keyPoints: keyPoints,
            decisions: decisions,
            actionItems: actionItems,
            bookmarkInsights: bookmarkInsights
        )
    }
}

private extension GeneratedDetailedMinutes {
    func replacing(overview: String) -> GeneratedDetailedMinutes {
        GeneratedDetailedMinutes(
            overview: overview,
            sections: sections,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions
        )
    }

    func replacing(
        sections: [DetailedMinutesSection]
    ) -> GeneratedDetailedMinutes {
        GeneratedDetailedMinutes(
            overview: overview,
            sections: sections,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions
        )
    }

    func replacing(decisions: [String]) -> GeneratedDetailedMinutes {
        GeneratedDetailedMinutes(
            overview: overview,
            sections: sections,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions
        )
    }

    func replacing(actionItems: [ActionItem]) -> GeneratedDetailedMinutes {
        GeneratedDetailedMinutes(
            overview: overview,
            sections: sections,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions
        )
    }

    func replacing(openQuestions: [String]) -> GeneratedDetailedMinutes {
        GeneratedDetailedMinutes(
            overview: overview,
            sections: sections,
            decisions: decisions,
            actionItems: actionItems,
            openQuestions: openQuestions
        )
    }
}

private extension Array where Element == ActionItem {
    func replacingAction(at index: Int, task: String) -> [ActionItem]? {
        guard let item = self[safe: index] else { return nil }
        return replacing(
            at: index,
            with: ActionItem(
                task: task,
                owner: item.owner,
                dueDate: item.dueDate
            )
        )
    }

    func replacingAction(at index: Int, owner: String) -> [ActionItem]? {
        guard let item = self[safe: index] else { return nil }
        return replacing(
            at: index,
            with: ActionItem(
                task: item.task,
                owner: owner,
                dueDate: item.dueDate
            )
        )
    }
}

private extension Array where Element == DetailedMinutesSection {
    func replacingSection(
        at index: Int,
        title: String
    ) -> [DetailedMinutesSection]? {
        guard let section = self[safe: index] else { return nil }
        return replacing(
            at: index,
            with: DetailedMinutesSection(
                title: title,
                timeRange: section.timeRange,
                speakers: section.speakers,
                content: section.content
            )
        )
    }

    func replacingSection(
        at index: Int,
        content: String
    ) -> [DetailedMinutesSection]? {
        guard let section = self[safe: index] else { return nil }
        return replacing(
            at: index,
            with: DetailedMinutesSection(
                title: section.title,
                timeRange: section.timeRange,
                speakers: section.speakers,
                content: content
            )
        )
    }

    func replacingSectionSpeaker(
        section index: Int,
        speaker speakerIndex: Int,
        with value: String
    ) -> [DetailedMinutesSection]? {
        guard let section = self[safe: index],
              let speakers = section.speakers.replacing(
                  at: speakerIndex,
                  with: value
              ) else { return nil }
        return replacing(
            at: index,
            with: DetailedMinutesSection(
                title: section.title,
                timeRange: section.timeRange,
                speakers: speakers,
                content: section.content
            )
        )
    }
}

extension MeetingTitleUpdateError {
    var userMessage: String {
        switch self {
        case .emptyTitle:
            "会议标题不能为空。"
        case .operationInProgress:
            "正在重命名该会议，请稍候。"
        case .missingNotionCredential:
            "请先在设置中保存 Notion Token，再重试重命名。"
        case .missingNotionPage:
            "找不到该会议对应的 Notion 页面，无法同步标题。"
        case .credentialAccessFailed:
            "无法读取 Notion Token，请重新保存后重试。"
        case .localUpdateFailed:
            "无法保存会议标题，请检查本地存储后重试。"
        case .invalidState:
            "会议正在总结或同步，暂时不能重命名。"
        case let .notion(error):
            switch error {
            case .unauthorized:
                "Notion Token 无效，请在设置中重新保存。"
            case .forbidden:
                "Notion 集成无权修改该页面，请检查页面共享权限。"
            case .pageNotFound:
                "找不到对应的 Notion 页面，请检查页面是否仍存在并已共享。"
            case .rateLimited:
                "Notion 请求过于频繁，请稍后重试。"
            case .timeout:
                "连接 Notion 超时，请检查网络后重试。"
            case .transport:
                "无法连接 Notion，请检查网络后重试。"
            case .server, .http:
                "Notion 服务暂时无法更新标题，请稍后重试。"
            case .invalidRequest:
                "Notion 拒绝了标题更新请求，请检查页面状态。"
            case .invalidResponse:
                "Notion 返回异常响应，请稍后重试。"
            }
        }
    }
}
