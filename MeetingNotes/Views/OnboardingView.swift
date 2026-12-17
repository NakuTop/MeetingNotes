import SwiftUI

struct OnboardingView: View {
    @Bindable var state: OnboardingState
    @State private var consentConfirmed = false

    var body: some View {
        AdaptiveGlassCard {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("会议记录，优先留在本机")
                            .font(.title2.bold())
                        Text("开始前请了解数据流向与录音责任。")
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 14) {
                    privacyRow(
                        symbol: "lock.macwindow",
                        title: "音频与本地转录保存在这台 Mac",
                        detail: "普通录音和导入在本机转写。仅选择「阿里云在线转录」时，本场音频和热词会发送到百炼。"
                    )
                    privacyRow(
                        symbol: "sparkles",
                        title: "按需生成纪要或进行跨会议问答",
                        detail: "文档生成使用所选的 DeepSeek 或 Codex。跨会问答发送预览中的摘录给 OpenAI。"
                    )
                    privacyRow(
                        symbol: "checkmark.shield",
                        title: "权限按需请求",
                        detail: "线下会议只需麦克风；在线会议会按需请求系统音频权限，无需共享桌面。截图另需屏幕录制权限。"
                    )
                }

                Toggle(isOn: $consentConfirmed) {
                    Text("我会在录音前告知参会者，并确认已取得必要许可")
                        .font(.callout.weight(.medium))
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("onboarding.recordingConsent")

                HStack {
                    Spacer()
                    Button("了解并继续") {
                        state.completePrivacyAndConsent()
                    }
                    .adaptivePrimaryButtonStyle()
                    .controlSize(.large)
                    .disabled(!consentConfirmed)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.complete")
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled()
    }

    private func privacyRow(
        symbol: String,
        title: String,
        detail: String
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 24)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
