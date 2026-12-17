import Foundation

@MainActor
final class AppContainer {
    private static var transcriptionModelStorage: TranscriptionModelStorage {
        let meetingNotesFolder = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("MeetingNotes", isDirectory: true)
        return TranscriptionModelStorage(
            modelsRoot: meetingNotesFolder.appendingPathComponent(
                "WhisperModels-v2",
                isDirectory: true
            ),
            legacyModelFolder: meetingNotesFolder.appendingPathComponent(
                "WhisperModels",
                isDirectory: true
            )
        )
    }
    private static var fluidAudioModelsFolder: URL {
        FileManager.default
            .urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )
            .first!
            .appendingPathComponent(
                "MeetingNotes/FluidAudioModels",
                isDirectory: true
            )
    }

    let repository: MeetingRepository
    let fileStore: MeetingFileStore
    let coordinator: MeetingCoordinator
    let panelController: FloatingPanelController
    let audioPlayerController: MeetingAudioPlayerController
    let audioOutputTester: any AudioOutputTesting
    let libraryViewModel: MeetingLibraryViewModel
    let settingsViewModel: SettingsViewModel
    let onboardingState: OnboardingState
    let transcriptionModelViewModel: TranscriptionModelViewModel
    let recordingPresentationStore: RecordingSessionPresentationStore
    let recordingAnnotationViewModel: RecordingAnnotationViewModel
    let updateCoordinator: UpdateCoordinator

    private let controlRouter: MeetingControlRouter
    private let settingsStore: AppSettingsStore
    private let voiceprintLibrary: LocalVoiceprintLibrary
    private let voiceprintReader: VoiceprintClipReader
    private let localASR: TranscriptionModelController
    private let summarizeAndArchiveUseCase: SummarizeAndArchiveUseCase
    let meetingDocumentsUseCase: MeetingDocumentsUseCase
    private let meetingTitleUpdater: any MeetingTitleUpdating
    private let speakerDiarizationRetryer:
        any MeetingSpeakerDiarizationRetrying
    private let operationGate: MeetingOperationGate
    private let pendingMeetingEditFlusher: MeetingDetailPendingEditFlusher

    init(
        repository: MeetingRepository,
        fileStore: MeetingFileStore,
        recordingsURL: URL,
        coordinatorDependencies: ((
            any RecordingPanelPresenting,
            any SpeakerDiarizationPreferenceReading,
            RecordingSessionPresentationStore
        ) -> MeetingCoordinatorDependencies)? = nil,
        modelPreparer: (any TranscriptionModelPreparing)? = nil,
        credentialStore: (any CredentialStore)? = nil,
        settingsStore: AppSettingsStore? = nil,
        deepSeekTester: (any DeepSeekConnectionTesting)? = nil,
        notionTester: (any NotionConnectionTesting)? = nil,
        summaryGenerator: (any MeetingSummaryGenerating)? = nil,
        detailedMinutesGenerator:
            (any MeetingDetailedMinutesGenerating)? = nil,
        notionArchiver: (any MeetingNotionArchiving)? = nil,
        documentArchiver: (any MeetingDocumentArchiving)? = nil,
        notionTitleUpdater: (any MeetingNotionTitleUpdating)? = nil,
        onboardingState: OnboardingState? = nil,
        systemRequirements: (any SystemRequirementChecking)? = nil,
        audioDeviceCatalog: (any AudioDeviceDiscovering)? = nil,
        audioInputTester: (any AudioDiagnosticSignalTesting)? = nil,
        audioOutputTester: (any AudioOutputTesting)? = nil,
        audioDiagnosticCoordinatorFactory:
            (any AudioDiagnosticCoordinatorCreating)? = nil,
        audioDiagnosticExplainer:
            (any AudioDiagnosticExplanationRequesting)? = nil,
        applicationUpdateDriver: ApplicationUpdateDriving? = nil,
        updateAbout: ApplicationUpdateAbout = .current(),
        screenshotCapture: (any MeetingScreenshotCapturing)? = nil,
        floatingPanelDefaults: UserDefaults = .standard
    ) {
        self.repository = repository
        self.fileStore = fileStore
        let pendingMeetingEditFlusher = MeetingDetailPendingEditFlusher()
        self.pendingMeetingEditFlusher = pendingMeetingEditFlusher
        let applicationUpdateDriver = applicationUpdateDriver
            ?? InertApplicationUpdateDriver()
        let updateCoordinator = UpdateCoordinator(
            driver: applicationUpdateDriver,
            activityPolicy: UpdateActivityPolicy(repository: repository),
            editFlusher: pendingMeetingEditFlusher
        )
        self.updateCoordinator = updateCoordinator
        if let sparkleDriver = applicationUpdateDriver
            as? SparkleUpdateDriver {
            sparkleDriver.onUpdateFound = { [weak updateCoordinator] source in
                updateCoordinator?.updateDidBecomeAvailable(source: source)
            }
            sparkleDriver.onNoUpdateFound = { [weak updateCoordinator] in
                updateCoordinator?.updateDidNotFindNewVersion()
            }
            sparkleDriver.onUpdateCheckFailed = { [weak updateCoordinator] in
                updateCoordinator?.updateCheckDidFail()
            }
            sparkleDriver.onRelaunchRequested = {
                [weak updateCoordinator] in
                guard let updateCoordinator else { return }
                updateCoordinator.updateDidBecomeAvailable(
                    source: .userInitiated
                )
                Task { [weak updateCoordinator] in
                    await updateCoordinator?.requestInstallation()
                }
            }
        }
        let settingsStore = settingsStore ?? AppSettingsStore()
        self.settingsStore = settingsStore
        let audioDeviceCatalog = audioDeviceCatalog ?? AudioDeviceCatalog()
        let permissionSystem = LiveCapturePermissionSystem()
        let speakerDiarizationPreference =
            MainActorSpeakerDiarizationPreferenceAdapter(
                settingsStore: settingsStore
            )
        let transcriptionQualityPreference =
            MainActorTranscriptionQualityPreferenceAdapter(
                settingsStore: settingsStore
            )
        let audioInputDevicePreference =
            MainActorAudioInputDevicePreferenceAdapter(
                settingsStore: settingsStore,
                deviceCatalog: audioDeviceCatalog
            )
        let audioOutputDevicePreference =
            MainActorAudioOutputDevicePreferenceAdapter(
                settingsStore: settingsStore,
                deviceCatalog: audioDeviceCatalog
            )
        let audioOutputTester = audioOutputTester ?? LiveAudioOutputTester(
            preference: audioOutputDevicePreference
        )
        self.audioOutputTester = audioOutputTester

        let controlRouter = MeetingControlRouter()
        self.controlRouter = controlRouter
        let recordingPresentationStore =
            RecordingSessionPresentationStore()
        self.recordingPresentationStore = recordingPresentationStore
        let recordingAnnotationViewModel = RecordingAnnotationViewModel(
            repository: repository,
            fileStore: fileStore,
            screenshotCapture: screenshotCapture
                ?? MeetingScreenshotCaptureService(),
            presentationStore: recordingPresentationStore
        )
        self.recordingAnnotationViewModel = recordingAnnotationViewModel

        let panelController = FloatingPanelController(
            defaults: floatingPanelDefaults,
            recordingPresentationStore: recordingPresentationStore,
            annotationViewModel: recordingAnnotationViewModel
        ) { [weak controlRouter] control in
            controlRouter?.handle(control)
        }
        self.panelController = panelController
        let panelPresenter = FloatingPanelPresenter(
            controller: panelController
        )
        let transcriptionModelController = TranscriptionModelController(
            storage: Self.transcriptionModelStorage
        )
        localASR = transcriptionModelController
        let credentialStore = credentialStore ?? KeychainCredentialStore()
        let routed = ProjectTranscriptionController(local: transcriptionModelController, credentials: credentialStore)
        let sourceLoader = MeetingAudioSourceLoader(fileStore: fileStore)
        let speakerDiarizer = FluidAudioSpeakerDiarizer(
            modelsDirectory: Self.fluidAudioModelsFolder,
            sourceLoader: sourceLoader
        )
        let voiceprintDirectory = Self.fluidAudioModelsFolder.deletingLastPathComponent()
            .appendingPathComponent("Voiceprints", isDirectory: true)
        voiceprintLibrary = LocalVoiceprintLibrary(
            store: EncryptedVoiceprintStore(directory: voiceprintDirectory,
                keys: VoiceprintKeychainKey(service:
                    (Bundle.main.bundleIdentifier ?? "com.shenminghao.MeetingNotes") + ".voiceprints")),
            extractor: DualVoiceprintExtractor(primary: speakerDiarizer), enabled: settingsStore.localVoiceprintsEnabled,
            retainOriginals: settingsStore.rememberVoices == true
        )
        voiceprintReader = VoiceprintClipReader(reader: MeetingTrackAudioReader(sourceLoader: sourceLoader))
        if let modelPreparer {
            transcriptionModelViewModel = TranscriptionModelViewModel(
                preparer: modelPreparer,
                selectedMode: settingsStore.transcriptionQualityMode
            )
        } else {
            transcriptionModelViewModel = TranscriptionModelViewModel(
                controller: transcriptionModelController,
                selectedMode: settingsStore.transcriptionQualityMode
            )
        }
        self.onboardingState = onboardingState ?? OnboardingState()
        let dependencies = coordinatorDependencies?(
            panelPresenter,
            speakerDiarizationPreference,
            recordingPresentationStore
        ) ?? .live(
            repository: repository,
            fileStore: fileStore,
            speakerDiarizationPreference: speakerDiarizationPreference,
            audioInputDevicePreference: audioInputDevicePreference,
            permissionSystem: permissionSystem,
            panel: panelPresenter,
            recordingPresentation: recordingPresentationStore,
            captureInterruptionReporter: controlRouter,
            sourceLoader: sourceLoader,
            transcriptionModelController: routed,
            transcriptionQualityPreference:
                transcriptionQualityPreference,
            speakerDiarizer: speakerDiarizer,
            liveSpeakerFactory: FluidAudioLiveSpeakerSessionFactory(
                modelsDirectory: Self.fluidAudioModelsFolder
                    .deletingLastPathComponent()
                    .appendingPathComponent("LiveFluidAudioModels", isDirectory: true)
                    .appendingPathComponent("speaker-diarization-coreml", isDirectory: true)
            )
        )
        let coordinator = MeetingCoordinator(
            dependencies: dependencies
        )
        self.coordinator = coordinator
        let httpClient = URLSessionHTTPClient()
        let operationGate = MeetingOperationGate()
        self.operationGate = operationGate
        let onlineTranscriptRebuilder = OnlineMeetingTranscriptRebuilder(
            reader: MeetingTrackAudioReader(sourceLoader: sourceLoader),
            sourceLoader: sourceLoader,
            diarizer: speakerDiarizer
        )
        let speakerDiarizationRetryer = SpeakerDiarizationRetryUseCase(
            repository: repository,
            sourceLoader: sourceLoader,
            diarizer: speakerDiarizer,
            operationGate: operationGate,
            onlineRebuilder: onlineTranscriptRebuilder,
            transcriptionServiceProvider:
                PreferredTranscriptionServiceProvider(
                    controller: transcriptionModelController,
                    preference: transcriptionQualityPreference
                ),
            sourceReviewer: OnlineSpeakerSourceReviewer(reader: MeetingTrackAudioReader(sourceLoader: sourceLoader))
        )
        self.speakerDiarizationRetryer = speakerDiarizationRetryer
        let titleUpdater = MeetingTitleUpdateUseCase(
            repository: repository,
            credentialStore: credentialStore,
            notionTitleUpdater: notionTitleUpdater
                ?? LiveMeetingNotionTitleUpdater(httpClient: httpClient),
            operationGate: operationGate
        )
        self.meetingTitleUpdater = titleUpdater
        let audioPlayerController = MeetingAudioPlayerController(
            sourceLoader: sourceLoader,
            waveformLoader: WaveformAnalyzer(fileStore: fileStore),
            engine: AVFoundationMeetingAudioPlaybackEngine(
                outputDevicePreference: audioOutputDevicePreference
            )
        )
        self.audioPlayerController = audioPlayerController
        let recoveryService = MeetingRecoveryService(
            repository: repository,
            fileStore: fileStore
        )
        let importReader = MeetingTrackAudioReader(sourceLoader: sourceLoader)
        let audioImporter = MeetingAudioImportUseCase(
            repository: repository, fileStore: fileStore, settings: settingsStore,
            coordinator: coordinator, operationGate: operationGate,
            serviceProvider: PreferredTranscriptionServiceProvider(
                controller: routed, preference: transcriptionQualityPreference),
            reader: importReader,
            finalizer: SpeakerAwareTranscriptFinalizer(reader: importReader,
                sourceLoader: sourceLoader, diarizer: speakerDiarizer)
        )
        let libraryViewModel = MeetingLibraryViewModel(
            repository: repository,
            fileDeleter: fileStore,
            preservation: VoicePreservation(library: voiceprintLibrary, reader: voiceprintReader, settings: settingsStore),
            starter: coordinator,
            audioImporter: audioImporter,
            titleUpdater: titleUpdater,
            operationGate: operationGate,
            playbackStopper: audioPlayerController,
            deletionPreparer: coordinator,
            recovery: recoveryService,
            systemRequirements: systemRequirements ?? SystemRequirements(),
            recordingsURL: recordingsURL
        )
        self.libraryViewModel = libraryViewModel
        let summaryGenerator = summaryGenerator
            ?? LiveMeetingSummaryGenerator(httpClient: httpClient)
        let notionArchiver = notionArchiver
            ?? LiveMeetingNotionArchiver(
                repository: repository,
                httpClient: httpClient,
                fileStore: fileStore
            )
        let meetingDocumentsUseCase = MeetingDocumentsUseCase(
            repository: repository,
            credentialStore: credentialStore,
            settingsStore: settingsStore,
            summaryGenerator: summaryGenerator,
            detailedMinutesGenerator: detailedMinutesGenerator
                ?? LiveMeetingDetailedMinutesGenerator(httpClient: httpClient),
            archiver: documentArchiver
                ?? LegacyMeetingDocumentNotionArchiver(
                    repository: repository,
                    archiver: notionArchiver
                ),
            operationGate: operationGate
        )
        self.meetingDocumentsUseCase = meetingDocumentsUseCase
        let summarizeAndArchiveUseCase = SummarizeAndArchiveUseCase(
            repository: repository,
            credentialStore: credentialStore,
            settingsStore: settingsStore,
            summaryGenerator: summaryGenerator,
            notionArchiver: notionArchiver,
            operationGate: operationGate,
            documentsUseCase: meetingDocumentsUseCase
        )
        self.summarizeAndArchiveUseCase = summarizeAndArchiveUseCase
        let microphoneProvider = AdaptiveMicrophoneSampleProvider()
        settingsViewModel = SettingsViewModel(
            credentialStore: credentialStore,
            settingsStore: settingsStore,
            deepSeekTester: deepSeekTester ?? LiveDeepSeekConnectionTester(
                httpClient: httpClient
            ),
            notionTester: notionTester ?? LiveNotionConnectionTester(
                httpClient: httpClient
            ),
            audioDeviceCatalog: audioDeviceCatalog,
            recordingActivity:
                MeetingCoordinatorAudioDiagnosticRecordingChecker(
                    coordinator: coordinator
                ),
            audioInputTester: audioInputTester
                ?? LiveMicrophoneAudioDiagnosticSignalTester(
                    provider: microphoneProvider,
                    inputPreference: audioInputDevicePreference
                ),
            audioOutputTester: audioOutputTester,
            diagnosticCoordinatorFactory: audioDiagnosticCoordinatorFactory
                ?? LiveAudioDiagnosticCoordinatorFactory(
                    recordingActivity:
                        MeetingCoordinatorAudioDiagnosticRecordingChecker(
                            coordinator: coordinator
                        ),
                    permissions: LiveAudioDiagnosticPermissionChecker(
                        system: permissionSystem
                    ),
                    inputDevice: LiveAudioDiagnosticInputDeviceChecker(
                        catalog: audioDeviceCatalog,
                        preference: audioInputDevicePreference
                    ),
                    outputTester: audioOutputTester,
                    inputPreference: audioInputDevicePreference
                ),
            diagnosticExplainer: audioDiagnosticExplainer
                ?? LiveAudioDiagnosticExplanationRequester(
                    httpClient: httpClient
                ),
            microphoneRuntime: microphoneProvider,
            updateCoordinator: updateCoordinator,
            updateAbout: updateAbout
        )
        controlRouter.afterStop = { [weak self] meetingID in
            guard let self else { return }
            self.prepareCompletedMeeting(meetingID, summarize: self.settingsStore.automaticSummary)
        }
        libraryViewModel.onImportCompleted = { [weak self] meetingID in
            // Importing or retrying a file never opts it in to remote summarization.
            self?.prepareCompletedMeeting(meetingID, summarize: false)
        }
        libraryViewModel.cancelVoicePreparation = { [weak self] meetingID in
            self?.pendingMeetingEditFlusher.existing(meetingID)?.cancelVoicePreparation()
        }
        controlRouter.connect(
            coordinator: coordinator,
            panelController: panelController,
            libraryViewModel: libraryViewModel,
            annotationViewModel: recordingAnnotationViewModel
        )
    }

    private func prepareCompletedMeeting(_ meetingID: UUID, summarize: Bool) {
        guard !libraryViewModel.deletingMeetingIDs.contains(meetingID),
              settingsStore.localVoiceprintsEnabled || summarize else { return }
        let detail = detailViewModel(for: meetingID)
        detail.load()
        if settingsStore.localVoiceprintsEnabled { detail.prepareMeetingVoices() }
        if summarize { detail.startDocumentGeneration(automatic: true) }
    }

    static func live() throws -> AppContainer {
        let repository = try MeetingRepository.persistent()
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        let recordingsRoot = applicationSupport
            .appendingPathComponent("MeetingNotes", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
        let fileStore = MeetingFileStore(rootURL: recordingsRoot)
        return AppContainer(
            repository: repository,
            fileStore: fileStore,
            recordingsURL: recordingsRoot,
            applicationUpdateDriver: SparkleUpdateDriver(
                configuration: .current()
            )
        )
    }

    static func inMemory() -> AppContainer {
        guard let repository = try? MeetingRepository.inMemory() else {
            preconditionFailure("Unable to initialize the in-memory database")
        }
        let recordingsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "MeetingNotes-\(UUID().uuidString)",
                isDirectory: true
            )
        return AppContainer(
            repository: repository,
            fileStore: MeetingFileStore(rootURL: recordingsRoot),
            recordingsURL: recordingsRoot,
            credentialStore: EphemeralCredentialStore(
                deepSeekAPIKey: "preview-deepseek-key",
                notionToken: "preview-notion-token"
            ),
            notionTitleUpdater: NoopMeetingNotionTitleUpdater()
        )
    }

    func makeVoiceprintManagementPanel() -> VoiceprintPanelModel {
        VoiceprintPanelModel(library: voiceprintLibrary, reader: voiceprintReader,
            settings: settingsStore, repository: repository, selection: nil, onConfirmName: { _ in false })
    }

    func detailViewModel(for meetingID: UUID) -> MeetingDetailViewModel {
        if let existing = pendingMeetingEditFlusher.existing(meetingID) {
            return existing
        }
        let viewModel = MeetingDetailViewModel(
            meetingID: meetingID,
            repository: repository,
            settingsStore: settingsStore,
            action: summarizeAndArchiveUseCase,
            documentManager: meetingDocumentsUseCase,
            titleUpdater: meetingTitleUpdater,
            speakerDiarizationRetryer: speakerDiarizationRetryer,
            recordingPresentationStore: recordingPresentationStore,
            fileStore: fileStore,
            voiceprintLibrary: voiceprintLibrary,
            voiceprintReader: voiceprintReader,
            localASR: localASR
        )
        pendingMeetingEditFlusher.register(viewModel)
        return viewModel
    }
}

private enum MeetingDetailPendingEditFlushError: Error {
    case localSaveFailed(UUID)
}

@MainActor
private final class MeetingDetailPendingEditFlusher:
    PendingMeetingEditFlushing {
    private struct Reference {
        weak var model: MeetingDetailViewModel?
    }

    // Views may still own a model during a transition. Preserve its identity
    // and include it in flushes without retaining every transcript forever.
    private var registered: [UUID: Reference] = [:]
    private var retained: [MeetingDetailViewModel] = []

    func existing(_ id: UUID) -> MeetingDetailViewModel? {
        guard let model = registered[id]?.model else { return nil }
        if retained.last !== model { register(model) }
        return model
    }

    func register(_ viewModel: MeetingDetailViewModel) {
        registered = registered.filter { $0.value.model != nil }
        registered[viewModel.meetingID] = Reference(model: viewModel)
        retained.removeAll { $0 === viewModel }
        retained.append(viewModel)
        // Keep the current detail and the last three idle meetings. Edits,
        // undo, failed saves, active recordings and ongoing jobs stay pinned.
        while retained.count > 4, let i = retained.dropLast().firstIndex(where: { $0.canEvictFromDetailCache }) {
            retained.remove(at: i)
        }
    }

    func flushAllEdits() async throws {
        for viewModel in registered.values.compactMap({ $0.model }) {
            await viewModel.flushEdits()
            if case .failed = viewModel.localSaveState {
                throw MeetingDetailPendingEditFlushError.localSaveFailed(
                    viewModel.meetingID
                )
            }
        }
    }
}

@MainActor
private final class MeetingControlRouter:
    MeetingCaptureInterruptionReporting {
    var afterStop: ((UUID) -> Void)?
    private var coordinator: MeetingCoordinator?
    private weak var panelController: FloatingPanelController?
    private weak var libraryViewModel: MeetingLibraryViewModel?
    private weak var annotationViewModel: RecordingAnnotationViewModel?

    func connect(
        coordinator: MeetingCoordinator,
        panelController: FloatingPanelController,
        libraryViewModel: MeetingLibraryViewModel,
        annotationViewModel: RecordingAnnotationViewModel
    ) {
        self.coordinator = coordinator
        self.panelController = panelController
        self.libraryViewModel = libraryViewModel
        self.annotationViewModel = annotationViewModel
    }

    func handle(_ control: FloatingControl) {
        guard let coordinator else { return }

        if control == .note {
            annotationViewModel?.beginNote()
            return
        }

        Task { [weak self] in
            do {
                switch control {
                case .record:
                    return
                case .pause:
                    try await coordinator.pauseOrResume()
                    let snapshot = await coordinator.snapshot()
                    self?.panelController?.setPaused(
                        snapshot.state == .paused
                    )
                case .stop:
                    await self?.annotationViewModel?.submitNote()
                    let meetingID = await coordinator.snapshot().meetingID
                    try await coordinator.stop()
                    self?.libraryViewModel?.load()
                    self?.libraryViewModel?.select(meetingID)
                    if let meetingID { self?.afterStop?(meetingID) }
                case .bookmark:
                    try await coordinator.bookmark()
                    self?.libraryViewModel?.load()
                case .note:
                    return
                case .screenshot:
                    await self?.annotationViewModel?.captureScreenshot()
                }
            } catch {
                self?.libraryViewModel?.reportControlFailure(error)
            }
        }
    }

    func captureInterrupted(meetingID: UUID) async {
        libraryViewModel?.load()
        libraryViewModel?.select(meetingID)
        libraryViewModel?.reportCaptureInterruption()
    }
}
