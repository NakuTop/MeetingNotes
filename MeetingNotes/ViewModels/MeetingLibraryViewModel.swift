import Foundation
import Observation

@MainActor
protocol MeetingLibraryRepository: AnyObject {
    func meetings() throws -> [MeetingRecord]
    func setPinned(meetingID: UUID, pinnedAt: Date?) throws
    func deleteMeeting(id: UUID) throws
}

extension MeetingRepository: MeetingLibraryRepository {}

protocol MeetingFileDeleting: Actor {
    func deleteMeetingDirectory(for meetingID: UUID) async throws
}

extension MeetingFileStore: MeetingFileDeleting {}

protocol MeetingStarting: Sendable {
    @discardableResult
    func start(
        mode: MeetingMode,
        onMeetingCreated: @Sendable @escaping (UUID) async -> Void
    ) async throws -> UUID
}

extension MeetingStarting {
    @discardableResult
    func start(mode: MeetingMode) async throws -> UUID {
        try await start(mode: mode, onMeetingCreated: { _ in })
    }
}

extension MeetingCoordinator: MeetingStarting {}

protocol MeetingDeletionPreparing: Sendable {
    func prepareForDeletion(id: UUID) async throws
}

struct NoopMeetingDeletionPreparer: MeetingDeletionPreparing {
    func prepareForDeletion(id: UUID) async throws { _ = id }
}

@MainActor
protocol MeetingRecovering: AnyObject {
    func recoverInterruptedDocuments(using gate: MeetingOperationGate) throws -> Int
    func recoverAllInterruptedMeetings() async throws -> [UUID]
}

extension MeetingRecovering {
    func recoverInterruptedDocuments(using gate: MeetingOperationGate) throws -> Int { 0 }
}

extension MeetingRecoveryService: MeetingRecovering {}

@MainActor
@Observable
final class MeetingLibraryViewModel {
    private struct ErrorPresentation: Equatable {
        var message: String?
        var repairPermissions: [CapturePermission] = []
        var failedStartMode: MeetingMode?
    }

    private let repository: any MeetingLibraryRepository
    private let fileDeleter: any MeetingFileDeleting
    let preservation: VoicePreservation?
    var needsVoiceDecision: Bool { preservation != nil && preservation?.settings.rememberVoices == nil }
    func decideVoiceMemory(_ enabled: Bool) {
        guard let service = preservation else { return }
        service.settings.rememberVoices = enabled
        if enabled { service.settings.localVoiceprintsEnabled = true }
        Task {
            await service.library.setRetention(enabled)
            if enabled { await service.library.setEnabled(true) }
        }
    }
    private let starter: any MeetingStarting
    private let audioImporter: (any MeetingAudioImporting)?
    private let titleUpdater: any MeetingTitleUpdating
    private let operationGate: MeetingOperationGate
    private let playbackStopper: any MeetingPlaybackStopping
    private let deletionPreparer: any MeetingDeletionPreparing
    private let recovery: (any MeetingRecovering)?
    private let systemRequirements: any SystemRequirementChecking
    private let recordingsURL: URL

    // One publication keeps the ordered sidebar and the selected item in sync.
    private struct LibraryIndex {
        let ordered: [MeetingRecord]
        let byID: [UUID: MeetingRecord]

        init(_ meetings: [MeetingRecord]) {
            ordered = meetings
            byID = Dictionary(meetings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    private var index = LibraryIndex([])
    var meetings: [MeetingRecord] { index.ordered }
    func listedMeeting(id: UUID) -> MeetingRecord? { index.byID[id] }

    var selectedMeetingID: UUID?
    private(set) var isStarting = false
    var isChoosingImportFile = false
    private(set) var cloudMeetingID: UUID?
    private var retryASR: RecordingASR = .local
    var cloudSessionActive: Bool {
        guard let id = cloudMeetingID, let meeting = listedMeeting(id: id) else { return false }
        return meeting.endedAt == nil && meeting.state.blocksCaptureSettingsChanges
    }
    private(set) var importProgress: MeetingAudioImportProgress?
    private(set) var importingMeetingID: UUID?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored var onImportCompleted: ((UUID) -> Void)?
    @ObservationIgnored var cancelVoicePreparation: ((UUID) -> Void)?
    var isImporting: Bool { importTask != nil }
    var canRetryImportedTranscription: Bool {
        guard !isStarting, !isImporting, let selectedMeeting else { return false }
        return !selectedMeeting.audioRemoved && selectedMeeting.state == .ready
            && selectedMeeting.lastErrorCode?.hasPrefix("audio_import_") == true
    }
    private(set) var deletingMeetingIDs: Set<UUID> = []
    private(set) var pinningMeetingIDs: Set<UUID> = []
    private(set) var renamingMeetingIDs: Set<UUID> = []
    private var errorPresentation = ErrorPresentation()
    private var didAttemptInterruptedMeetingRecovery = false
    private(set) var systemRequirementsSnapshot: SystemRequirementsSnapshot

    var errorMessage: String? { errorPresentation.message }
    var permissionRepairPermissions: [CapturePermission] {
        errorPresentation.repairPermissions
    }
    var lastFailedStartMode: MeetingMode? {
        errorPresentation.failedStartMode
    }

    init(
        repository: any MeetingLibraryRepository,
        fileDeleter: any MeetingFileDeleting,
        preservation: VoicePreservation? = nil,
        starter: any MeetingStarting,
        audioImporter: (any MeetingAudioImporting)? = nil,
        titleUpdater: any MeetingTitleUpdating,
        operationGate: MeetingOperationGate,
        playbackStopper: any MeetingPlaybackStopping,
        deletionPreparer: any MeetingDeletionPreparing =
            NoopMeetingDeletionPreparer(),
        recovery: (any MeetingRecovering)? = nil,
        systemRequirements: any SystemRequirementChecking = SystemRequirements(),
        recordingsURL: URL = FileManager.default.temporaryDirectory
    ) {
        self.repository = repository
        self.fileDeleter = fileDeleter
        self.preservation = preservation
        self.starter = starter
        self.audioImporter = audioImporter
        self.titleUpdater = titleUpdater
        self.operationGate = operationGate
        self.playbackStopper = playbackStopper
        self.deletionPreparer = deletionPreparer
        self.recovery = recovery
        self.systemRequirements = systemRequirements
        self.recordingsURL = recordingsURL
        systemRequirementsSnapshot = systemRequirements.snapshot(
            for: recordingsURL
        )
    }

    var selectedMeeting: MeetingRecord? {
        guard let selectedMeetingID else { return nil }
        return listedMeeting(id: selectedMeetingID)
    }

    func load() {
        // Disk capacity is checked immediately before starting/importing.
        // A list reload only needs to publish membership or order changes.
        do {
            let latest = try repository.meetings()
            if !index.ordered.elementsEqual(latest, by: { $0 === $1 }) {
                index = LibraryIndex(latest)
            }
            if let selectedMeetingID, listedMeeting(id: selectedMeetingID) == nil {
                self.selectedMeetingID = nil
            }
            setErrorPresentation()
        } catch {
            setErrorPresentation(message: "无法加载会议记录，请重试。")
        }
    }

    func recoverInterruptedMeetings() async {
        guard !didAttemptInterruptedMeetingRecovery else { return }
        didAttemptInterruptedMeetingRecovery = true
        guard let recovery else {
            load()
            return
        }

        var documentNotice: String?
        do {
            let count = try recovery.recoverInterruptedDocuments(using: operationGate)
            if count > 0 {
                documentNotice = "已恢复上次中断的文档任务状态，已有内容保留。可在会议中重新生成或同步。"
            }
        } catch {
            documentNotice = "部分文档状态未能恢复，请打开对应会议重试。"
        }
        do {
            let recoveredIDs = try await recovery
                .recoverAllInterruptedMeetings()
            load()
            if !recoveredIDs.isEmpty {
                setErrorPresentation(
                    message: "已恢复上次意外中断的会议，并保留所有已写入本地的录音。" + (documentNotice ?? "")
                )
            } else if let documentNotice {
                setErrorPresentation(message: documentNotice)
            }
        } catch {
            load()
            setErrorPresentation(
                message: "发现上次未完成的会议，但自动恢复失败。原始本地文件未被删除。"
            )
        }
    }

    func select(_ meetingID: UUID?) {
        selectedMeetingID = meetingID
    }

    func returnHome() {
        selectedMeetingID = nil
    }

    func togglePinned(id: UUID, at date: Date = .now) {
        guard !pinningMeetingIDs.contains(id) else { return }
        guard let meeting = meetingForOperation(id: id) else {
            setErrorPresentation(message: "找不到要置顶的会议，请刷新后重试。")
            return
        }
        let targetDate: Date? = meeting.isPinned ? nil : date
        pinningMeetingIDs.insert(id)
        setErrorPresentation()
        defer { pinningMeetingIDs.remove(id) }

        do {
            try repository.setPinned(meetingID: id, pinnedAt: targetDate)
            load()
        } catch {
            setErrorPresentation(
                message: targetDate == nil
                    ? "无法取消置顶会议，请重试。"
                    : "无法置顶会议，请重试。"
            )
        }
    }

    func renameMeeting(id: UUID, title: String) async -> Bool {
        guard !renamingMeetingIDs.contains(id) else { return false }
        guard let meeting = meetingForOperation(id: id) else {
            setErrorPresentation(message: "找不到要重命名的会议，请刷新后重试。")
            return false
        }
        guard canRename(meeting) else {
            setErrorPresentation(
                message: MeetingTitleUpdateError
                    .invalidState(meeting.state)
                    .userMessage
            )
            return false
        }
        renamingMeetingIDs.insert(id)
        setErrorPresentation()
        defer { renamingMeetingIDs.remove(id) }

        do {
            try await titleUpdater.updateTitle(meetingID: id, title: title)
            load()
            return true
        } catch is CancellationError {
            return false
        } catch let error as MeetingTitleUpdateError {
            setErrorPresentation(message: error.userMessage)
            return false
        } catch {
            setErrorPresentation(message: "无法重命名会议，请稍后重试。")
            return false
        }
    }

    func startMeeting(mode: MeetingMode, asr: RecordingASR = .local) async {
        guard !isStarting else { return }
        setErrorPresentation()
        refreshSystemRequirements()
        guard systemRequirementsSnapshot.isSupportedPlatform else {
            setErrorPresentation(
                message: "仅支持 macOS 15 或更高版本的 Apple Silicon Mac。"
            )
            return
        }
        guard systemRequirementsSnapshot.hasEnoughDiskSpace else {
            setErrorPresentation(
                message: "可用磁盘空间不足 2 GB，无法安全开始录音。"
            )
            return
        }
        isStarting = true
        defer { isStarting = false }

        do {
            ASRStatus.shared.reset()
            retryASR = asr
            let createdMeetingID = try await RecordingASR.$current.withValue(asr) {
                try await starter.start(
                    mode: mode,
                    onMeetingCreated: { [weak self] meetingID in
                        await self?.presentCreatedMeeting(meetingID)
                    }
                )
            }
            cloudMeetingID = asr != .local ? createdMeetingID : nil
            load()
            selectedMeetingID = createdMeetingID
        } catch is CancellationError {
            load()
        } catch CloudSetupError.needsConfiguration {
            load()
            setErrorPresentation(message: "请在设置的「阿里云在线转录」中填写工作空间和密钥。本次没有开始录音。")
        } catch {
            load()
            let message = Self.message(for: error, operation: .start)
            if case let MeetingCoordinatorError.permissionDenied(permissions) =
                error {
                setErrorPresentation(
                    message: message,
                    repairPermissions: permissions.sorted {
                        Self.permissionRank($0) < Self.permissionRank($1)
                    },
                    failedStartMode: mode
                )
            } else {
                setErrorPresentation(message: message)
            }
        }
    }

    func chooseLocalRecording() {
        guard !isStarting, !isImporting else { return }
        isChoosingImportFile = true
    }

    func importLocalRecording(from url: URL) {
        guard !isStarting, !isImporting, let audioImporter else { return }
        refreshSystemRequirements()
        guard systemRequirementsSnapshot.isSupportedPlatform, systemRequirementsSnapshot.hasEnoughDiskSpace else {
            setErrorPresentation(message: "系统不受支持或可用磁盘空间不足 2 GB，无法安全导入录音。")
            return
        }
        ASRStatus.shared.reset()
        beginImportTask { [weak self] in
            try await audioImporter.importRecording(from: url, onCreated: { id in
                MeetingProjects.shared.assign(id, to: MeetingProjects.shared.active)
                self?.importingMeetingID = id
                self?.load()
                self?.selectedMeetingID = id
            }, onProgress: { [weak self] progress in
                self?.importProgress = progress
            })
        }
    }

    func retryImportedTranscription() {
        guard canRetryImportedTranscription, let id = selectedMeetingID, let audioImporter else { return }
        importingMeetingID = id
        cancelVoicePreparation?(id)
        beginImportTask { [weak self] in
            try await audioImporter.retryTranscription(meetingID: id, onProgress: { [weak self] progress in
                self?.importProgress = progress
            })
            return id
        }
    }

    func cancelImport() { importTask?.cancel() }

    func reportImportSelectionFailure(_ error: Error) {
        if (error as NSError).code != NSUserCancelledError {
            setErrorPresentation(message: "无法打开选中的录音，请重新选择文件。")
        }
    }

    private func beginImportTask(_ action: @escaping @MainActor () async throws -> UUID) {
        isStarting = true
        setErrorPresentation()
        importTask = Task { [weak self] in
            guard let self else { return }
            defer { isStarting = false; importTask = nil; importProgress = nil; importingMeetingID = nil }
            do {
                let completedID = try await action()
                load()
                if !Task.isCancelled { onImportCompleted?(completedID) }
            } catch is CancellationError {
                load()
                setErrorPresentation(message: "已取消处理。原始文件未被修改；若录音已导入，可点击重试转录继续。")
            } catch let error as LocalAudioImportError {
                load()
                setErrorPresentation(message: error.localizedDescription)
            } catch MeetingCoordinatorError.operationInProgress {
                load()
                setErrorPresentation(message: "当前有录音或其他任务正在处理，请结束后再导入录音。")
            } catch {
                load()
                setErrorPresentation(message: "无法导入这份录音，请确认文件可播放且磁盘空间充足。原始文件未被修改。")
            }
        }
    }

    func retryLastStart() async {
        guard !isStarting, let mode = lastFailedStartMode else { return }
        setErrorPresentation()
        await startMeeting(mode: mode, asr: retryASR)
    }

    enum Removal: String, CaseIterable {
        case audioOnly = "仅删除录音"
        case keepVoices = "删除会议，保留声纹"
        case purge = "彻底删除"
    }

    func deleteMeeting(id: UUID) async {
        await deleteMeeting(id: id, mode: .keepVoices, preview: nil)
    }

    func deleteMeeting(id: UUID, mode: Removal, preview: VoiceImpact?) async {
        guard !deletingMeetingIDs.contains(id) else { return }
        guard meetingForOperation(id: id) != nil else {
            setErrorPresentation(message: "找不到要删除的会议，请刷新后重试。")
            return
        }
        deletingMeetingIDs.insert(id)
        setErrorPresentation()
        defer { deletingMeetingIDs.remove(id) }
        if selectedMeetingID == id && mode != .audioOnly {
            selectedMeetingID = nil
        }

        do {
            try await operationGate.acquireWhenAvailable(.delete, for: id)
            defer { operationGate.release(.delete, for: id) }
            try await deletionPreparer.prepareForDeletion(id: id)
            await playbackStopper.stopAndWait(meetingID: id)
            guard let current = meetingForOperation(id: id) else { throw VoiceprintError.staleOperation }
            if let preview, preview.meeting != id || preview.contentRevision != current.contentRevision {
                throw VoiceprintError.staleOperation
            }
            cancelVoicePreparation?(id)
            if let files = fileDeleter as? MeetingFileStore, let repo = repository as? MeetingRepository {
                if mode == .audioOnly && (current.audioRemoved || current.endedAt == nil ||
                    current.state.blocksCaptureSettingsChanges) { throw VoiceprintError.staleOperation }
                let staged = try await files.stageRemoval(of: id, audioOnly: mode == .audioOnly)
                var purging = false
                do {
                    if mode == .purge {
                        guard let preview, let preservation else { throw VoiceprintError.staleOperation }
                        try await preservation.library.stageVoiceRemoval(meetingID: id, expecting: preview.libraryRevision)
                        purging = true
                    }
                    if let preview, current.contentRevision != preview.contentRevision { throw VoiceprintError.staleOperation }
                    if mode == .audioOnly { try repo.markAudioRemoved(id: id) }
                    else { try repo.deleteMeeting(id: id) }
                } catch {
                    var restoreError: Error?
                    if let staged {
                        do { try await files.restoreRemoval(staged) } catch { restoreError = error }
                    }
                    if purging { try await preservation?.library.finishVoiceRemoval(meetingID: id, committed: false) }
                    throw restoreError ?? error
                }
                if purging { try await preservation?.library.finishVoiceRemoval(meetingID: id, committed: true) }
                if mode != .audioOnly { MeetingProjects.shared.forget(id) }
                load()
                if let staged { try await files.finishRemoval(staged) }
            } else {
                guard mode == .keepVoices else { throw VoiceprintError.staleOperation }
                try await fileDeleter.deleteMeetingDirectory(for: id)
                try repository.deleteMeeting(id: id)
                MeetingProjects.shared.forget(id)
                load()
            }
        } catch is CancellationError {
            return
        } catch VoiceprintError.manualDependency {
            setErrorPresentation(message: "其他会议的原声或手动样本仍依赖本场声纹。请先在声纹库核对，或选择保留声纹。")
        } catch VoiceprintError.staleOperation {
            setErrorPresentation(message: "会议或声纹已变化，请重新查看删除影响。")
        } catch {
            setErrorPresentation(
                message: Self.message(for: error, operation: .delete)
            )
        }
    }

    func canSummarize(meetingIn state: RecordingState) -> Bool {
        state == .ready
    }

    func canDelete(_ meeting: MeetingRecord) -> Bool {
        meeting.id != importingMeetingID
    }

    func canRename(_ meeting: MeetingRecord) -> Bool {
        switch meeting.state {
        case .summarizing, .archiving:
            false
        case .idle, .preparing, .recording, .paused, .finalizing,
                .ready, .summaryReady, .archived:
            true
        }
    }

    func shouldHighlightTranscript(
        start: TimeInterval,
        end: TimeInterval,
        bookmarkTimes: [TimeInterval]
    ) -> Bool {
        bookmarkTimes.contains {
            BookmarkWindow(bookmarkTime: $0).intersects(
                transcriptStart: start,
                transcriptEnd: end
            )
        }
    }

    func dismissError() {
        setErrorPresentation()
    }

    func reportControlFailure(_ error: Error) {
        setErrorPresentation(
            message: Self.message(for: error, operation: .control)
        )
    }

    func reportCaptureInterruption() {
        setErrorPresentation(
            message: "录音意外中断，已保存中断前的内容。请检查会议内容后重新开始录音。"
        )
    }

    func refreshSystemRequirements() {
        systemRequirementsSnapshot = systemRequirements.snapshot(
            for: recordingsURL
        )
    }

    private func meetingForOperation(id: UUID) -> MeetingRecord? {
        listedMeeting(id: id)
            ?? (try? repository.meetings().first { $0.id == id })
    }

    private func presentCreatedMeeting(_ meetingID: UUID) {
        MeetingProjects.shared.assign(meetingID, to: MeetingProjects.shared.active)
        load()
        guard listedMeeting(id: meetingID) != nil else { return }
        selectedMeetingID = meetingID
    }

    private func setErrorPresentation(
        message: String? = nil,
        repairPermissions: [CapturePermission] = [],
        failedStartMode: MeetingMode? = nil
    ) {
        let presentation = ErrorPresentation(
            message: message,
            repairPermissions: repairPermissions,
            failedStartMode: failedStartMode
        )
        if presentation != errorPresentation { errorPresentation = presentation }
    }

    private enum Operation {
        case start
        case delete
        case control
    }

    private static func message(
        for error: Error,
        operation: Operation
    ) -> String {
        if let error = error as? SystemAudioCaptureError {
            return error.localMessage
        }
        if case MeetingCoordinatorError.capturePipelineFailed = error {
            return "未检测到有效录音。请打开设置并运行“智能诊断”。"
        }
        if case let MeetingCoordinatorError.permissionDenied(permissions) = error {
            let names = permissions.sorted {
                permissionRank($0) < permissionRank($1)
            }.map {
                switch $0 {
                case .microphone: "麦克风"
                case .screenRecording: "屏幕与系统音频录制"
                }
            }.joined(separator: "、")
            let relaunchHint = permissions.contains(.screenRecording)
                ? "屏幕录制权限更改后，macOS 可能要求完全退出并重新打开 App。"
                : ""
            return "缺少\(names)权限，请在系统设置中允许后重试。\(relaunchHint)"
        }

        switch operation {
        case .start:
            return "无法开始会议，请检查权限和音频设备后重试。"
        case .delete:
            return "无法完整删除会议，请重试。"
        case .control:
            return "录音操作未完成，请返回主窗口重试。"
        }
    }

    private static func permissionRank(_ permission: CapturePermission) -> Int {
        switch permission {
        case .microphone: 0
        case .screenRecording: 1
        }
    }
}
