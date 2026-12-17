import SwiftUI

struct ClipRetryRequest: Identifiable {
    let id = UUID()
    let target: MeetingTranscriptEditTarget
    let revision: Int
}

struct ClipRetryView: View {
    let request: ClipRetryRequest
    let detail: MeetingDetailViewModel
    let player: MeetingAudioPlayerController
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var language = ""
    @State private var proposed = ""
    @State private var info = ""
    @State private var task: Task<Void,Never>?
    @State private var saving = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("本段重新转写").font(.title2.bold())
                Spacer()
                Button("回听",systemImage: "play.circle") {
                    player.playExcerpt(start: request.target.anchorStartTime, end: request.target.anchorEndTime)
                }
            }
            Text("当前文字").font(.headline)
            ScrollView { Text(detail.transcriptDraftText(for: request.target)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 90)
            HStack {
                Picker("语言",selection: $language) {
                    Text("自动").tag(""); Text("中文").tag("zh"); Text("英语").tag("en")
                }.pickerStyle(.segmented)
                Button("用本机模型重试") { retry() }.disabled(task != nil)
            }.disabled(saving)
            if task != nil { HStack { ProgressView().controlSize(.small); Text("正在本机转写…") } }
            if !info.isEmpty { Text(info).foregroundStyle(.secondary) }
            TextEditor(text: $proposed).font(.body).padding(6).border(.quaternary).disabled(task != nil || saving)
            HStack {
                Text("采纳后按手动修订保存，原录音不变。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.disabled(saving).keyboardShortcut(.cancelAction)
                Button("采纳本段") {
                    saving = true
                    Task {
                        if await detail.useRetry(proposed, target: request.target, revision: request.revision) {
                            changed(); dismiss()
                        } else { info = "内容已变化或尚未保存，请返回转录核对后重试。" }
                        saving = false
                    }
                }.disabled(task != nil || saving || proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .buttonStyle(.borderedProminent)
            }
        }.padding(22).frame(width: 600,height: 450)
        .onDisappear { task?.cancel(); player.stopExcerpt() }
    }
    private func retry() {
        info = ""; proposed = ""
        task = Task {
            defer { task = nil }
            do {
                let text = try await detail.retryClip(request.target, language: language.isEmpty ? nil : language)
                try Task.checkCancellation()
                proposed = text
                if text.isEmpty { info = "没有找到清晰语音，请回听后核对。" }
            } catch is CancellationError { }
            catch { info = "本段重试失败，请检查本地录音和模型。已有文字未改动。" }
        }
    }
}
