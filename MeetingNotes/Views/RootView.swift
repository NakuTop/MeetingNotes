import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    @State private var showProjects = false
    private let ownedContainer: AppContainer?
    @Bindable var viewModel: MeetingLibraryViewModel
    @Bindable var onboardingState: OnboardingState
    @Bindable var transcriptionModelViewModel: TranscriptionModelViewModel
    private let audioPlayerController: MeetingAudioPlayerController
    let makeDetailViewModel: (UUID) -> MeetingDetailViewModel

    init(
        viewModel: MeetingLibraryViewModel,
        onboardingState: OnboardingState,
        transcriptionModelViewModel: TranscriptionModelViewModel,
        audioPlayerController: MeetingAudioPlayerController,
        makeDetailViewModel: @escaping (UUID) -> MeetingDetailViewModel
    ) {
        ownedContainer = nil
        self.viewModel = viewModel
        self.onboardingState = onboardingState
        self.transcriptionModelViewModel = transcriptionModelViewModel
        self.audioPlayerController = audioPlayerController
        self.makeDetailViewModel = makeDetailViewModel
    }

    init() {
        let container = AppContainer.inMemory()
        ownedContainer = container
        viewModel = container.libraryViewModel
        onboardingState = container.onboardingState
        transcriptionModelViewModel = container.transcriptionModelViewModel
        audioPlayerController = container.audioPlayerController
        makeDetailViewModel = { meetingID in
            container.detailViewModel(for: meetingID)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.systemRequirementsSnapshot.isSupportedPlatform {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    MeetingSidebarView(viewModel: viewModel)
                        .toolbar {
                            ToolbarItem {
                                Button {
                                    if let selected = viewModel.selectedMeetingID, let owner = MeetingProjects.shared.project(of: selected) {
                                        MeetingProjects.shared.active = owner
                                    }
                                    showProjects = true
                                } label: {
                                    Label("会议项目", systemImage: "folder.badge.gearshape")
                                }.disabled(viewModel.isStarting).help("会前准备、跨会议问答与专业词库").keyboardShortcut("j", modifiers: .command)
                            }
                            if viewModel.selectedMeetingID != nil {
                                ToolbarItem {
                                    Button { viewModel.chooseLocalRecording() } label: {
                                        Label("导入录音", systemImage: "square.and.arrow.down")
                                    }
                                    .disabled(viewModel.isStarting)
                                    .help("导入本地录音（⌘I）")
                                    .keyboardShortcut("i", modifiers: .command)
                                    .accessibilityIdentifier("meeting.import.toolbar")
                                }
                            }
                        }
                        .sheet(isPresented: $showProjects) {
                            ProjectWorkbench(library: viewModel, player: audioPlayerController)
                        }
                        .navigationSplitViewColumnWidth(min: 260, ideal: 300)
                } detail: {
                    Group {
                        if let meeting = viewModel.selectedMeeting {
                            // The detail and sidebar observe the same SwiftData record.
                            // Editing its contents does not change membership or sort order.
                            MeetingDetailView(
                                viewModel: makeDetailViewModel(meeting.id),
                                audioPlayerController: audioPlayerController,
                                onReturnHome: {
                                    viewModel.returnHome()
                                }
                            )
                            .id(meeting.id)
                            .transition(detailTransition)
                        } else {
                            VStack(spacing: 0) {
                                StartMeetingView(viewModel: viewModel)
                                ModelStatusView(
                                    viewModel: transcriptionModelViewModel
                                )
                                .padding(.horizontal, 28)
                                .padding(.bottom, 22)
                            }
                            .transition(detailTransition)
                        }
                    }
                    .animation(
                        AppVisualPolicy.motion(reduceMotion: reduceMotion)
                            .animation,
                        value: viewModel.selectedMeetingID
                    )
                }
            } else {
                ContentUnavailableView(
                    "此 Mac 不受支持",
                    systemImage: "macbook.and.iphone",
                    description: Text(
                        "会议记录需要 macOS 15 或更高版本的 Apple Silicon Mac。"
                    )
                )
            }

            MeetingActivityNotices(viewModel: viewModel)
            if let errorMessage = viewModel.errorMessage {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(
                        viewModel.permissionRepairPermissions,
                        id: \.self
                    ) { permission in
                        if let url = SystemRequirements.settingsURL(
                            for: permission
                        ) {
                            Link(destination: url) {
                                Label(
                                    repairTitle(for: permission),
                                    systemImage: "gear"
                                )
                            }
                            .controlSize(.small)
                        }
                    }
                    if !viewModel.permissionRepairPermissions.isEmpty {
                        Button {
                            Task {
                                await viewModel.retryLastStart()
                            }
                        } label: {
                            Label("重新检测", systemImage: "arrow.clockwise")
                        }
                        .controlSize(.small)
                        .disabled(
                            viewModel.isStarting
                                || viewModel.lastFailedStartMode == nil
                        )
                        .accessibilityIdentifier("permission.recheck")
                    }
                    Button("关闭") {
                        viewModel.dismissError()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .adaptiveGlassSurface(
                    in: RoundedRectangle(
                        cornerRadius: 14,
                        style: .continuous
                    ),
                    tint: .orange.opacity(0.08)
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("app.windowGlassSurface")
        .containerBackground(for: .window) {
            AppWindowGlassBackground()
        }
        .fileImporter(isPresented: $viewModel.isChoosingImportFile, allowedContentTypes: [.audio]) { result in
            switch result {
            case let .success(url): viewModel.importLocalRecording(from: url)
            case let .failure(error): viewModel.reportImportSelectionFailure(error)
            }
        }
        .task {
            await viewModel.recoverInterruptedMeetings()
            await transcriptionModelViewModel.refreshStatuses()
            if transcriptionModelViewModel.selectedMode == .balanced,
               transcriptionModelViewModel.selectedStatus == .notDownloaded {
                await transcriptionModelViewModel.prepareBalancedIfNeeded()
            }
        }
        .sheet(
            isPresented: Binding(
                get: {
                    onboardingState.shouldPresentPrivacyAndConsent
                },
                set: { _ in }
            )
        ) {
            OnboardingView(state: onboardingState)
        }
        .alert("在这台 Mac 上记住说话人？", isPresented: Binding(
            get: { !onboardingState.shouldPresentPrivacyAndConsent && viewModel.needsVoiceDecision },
            set: { _ in }
        )) {
            Button("已获同意，开启记忆") { viewModel.decideVoiceMemory(true) }
            Button("只标注姓名", role: .cancel) { viewModel.decideVoiceMemory(false) }
        } message: {
            Text("请先取得说话人同意。确认姓名时会学习声纹，每人最多加密保留 5 分钟清晰原声，用于回听和模型升级。只存本机，删除会议时可选择保留或清除。选择会一直记住，可在设置的声纹库中更改。")
        }
        .task(id: viewModel.preservation?.allowed) {
            if let service = viewModel.preservation, service.allowed {
                await service.upgradeIfNeeded()
            }
        }
    }

    private func repairTitle(for permission: CapturePermission) -> String {
        switch permission {
        case .microphone: "打开麦克风设置"
        case .screenRecording: "打开屏幕录制设置"
        }
    }

    private var detailTransition: AnyTransition {
        let motion = AppVisualPolicy.motion(reduceMotion: reduceMotion)
        return .opacity.combined(with: .scale(scale: motion.scale))
    }
}

// Keep frequent import and retry progress updates local to the banners.
private struct MeetingActivityNotices: View {
    let viewModel: MeetingLibraryViewModel

    var body: some View {
        Group {
            if viewModel.cloudSessionActive || ASRStatus.shared.notice != nil || ASRStatus.shared.retries > 0 {
                HStack {
                    if viewModel.cloudSessionActive { Label("本场使用阿里云转写", systemImage: "cloud").foregroundStyle(.orange) }
                    if let note = ASRStatus.shared.notice { Text(note) }
                    if ASRStatus.shared.retries > 0 {
                        Text("异常重试 \(ASRStatus.shared.retries) 段，找回 \(ASRStatus.shared.recovered) 段")
                    }
                }.font(.callout).padding(8)
            }
            if let progress = viewModel.importProgress {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(progress.message).frame(maxWidth: .infinity, alignment: .leading)
                    Button("取消处理") { viewModel.cancelImport() }
                }.padding(12)
                .accessibilityIdentifier("meeting.import.progress")
            }
            if viewModel.canRetryImportedTranscription {
                HStack {
                    Text("本地录音已保留，可继续转录。")
                    Spacer()
                    Button("重试转录") { viewModel.retryImportedTranscription() }
                        .accessibilityIdentifier("meeting.import.retry")
                }.padding(12)
            }
        }
    }
}
