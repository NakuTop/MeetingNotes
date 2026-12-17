import SwiftUI

struct StartMeetingView: View {
    let viewModel: MeetingLibraryViewModel
    @State private var chooseCloudMode = false
    @State private var enhanced = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 20) {
            Text(MeetingProjects.shared.current?.name ?? "开始会议").font(.title2.weight(.semibold))
            HStack(spacing: 14) {
                meetingButton(title: "线下会议", symbol: "person.2.fill", mode: .offline)
                meetingButton(title: "在线会议", symbol: "display", mode: .online)
            }
            HStack(spacing: 14) {
                Button { enhanced = false; chooseCloudMode = true } label: {
                    Label("阿里云在线转录", systemImage: "cloud")
                        .frame(minWidth: 150, minHeight: 28)
                }
                .accessibilityIdentifier("meeting.start.aliyun")
                .popover(isPresented: $chooseCloudMode) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("仅本场使用阿里云").font(.headline)
                        Picker("转写方式", selection: $enhanced) {
                            Text("快速转写").tag(false)
                            Text("千问 3.1 · 增强分人").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                        if enhanced {
                            Text("按片段识别换人，会后在本机对齐全场编号。本场开启说话人分离。")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        Text("本场音频和专业热词将发送给百炼，可能计费。网络异常会切回本机。")
                            .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                        Button("线下会议 · 麦克风", systemImage: "mic") { startCloud(.offline) }
                        Button("在线会议 · 系统声音与麦克风", systemImage: "display") { startCloud(.online) }
                        Button("设置阿里云密钥…") { chooseCloudMode = false; openSettings() }
                            .buttonStyle(.link)
                    }.frame(width: 300, alignment: .leading).padding(18)
                }
                Button { viewModel.chooseLocalRecording() } label: {
                    Label("导入本地录音", systemImage: "waveform.badge.plus")
                        .frame(minWidth: 150, minHeight: 28)
                }
                .keyboardShortcut("i", modifiers: .command)
                .accessibilityIdentifier("meeting.import.audio")
            }.controlSize(.large)
            Text("普通录音和导入均在本机转写").font(.callout).foregroundStyle(.secondary)
            if viewModel.isStarting && !viewModel.isImporting { ProgressView("正在准备录音…").controlSize(.small) }
        }
        .disabled(viewModel.isStarting)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func startCloud(_ mode: MeetingMode) {
        chooseCloudMode = false
        let provider: RecordingASR = enhanced ? .qwen : .aliyun
        Task { await viewModel.startMeeting(mode: mode, asr: provider) }
    }

    private func meetingButton(title: String, symbol: String, mode: MeetingMode) -> some View {
        Button {
            Task { await viewModel.startMeeting(mode: mode) }
        } label: {
            Label(title, systemImage: symbol)
                .font(.title3.weight(.semibold))
                .frame(minWidth: 150, minHeight: 54)
        }
        .adaptivePrimaryButtonStyle()
        .controlSize(.large)
        .keyboardShortcut(mode == .offline ? "1" : "2", modifiers: [.command])
        .accessibilityIdentifier("meeting.start.\(mode.rawValue)")
    }
}
