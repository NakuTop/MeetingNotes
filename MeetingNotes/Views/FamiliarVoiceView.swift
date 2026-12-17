import SwiftUI

struct FamiliarVoiceView: View {
    let detail: MeetingDetailViewModel
    let player: MeetingAudioPlayerController
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var results: [FamiliarVoice] = []
    @State private var notice = ""
    @State private var busy = false
    @State private var confirmed: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("识别本场熟人").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("每人最多抽取 13 段，与其他会议的声纹比对。「同组佐证」默认不选，请回听后勾选。")
                .foregroundStyle(.secondary)
            if busy { ProgressView("正在本机比对…").controlSize(.small) }
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(results) { item in
                        GroupBox {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("\(item.suggestion.needsListening ? "请回听核对" : "可能是") \(item.suggestion.name)").font(.headline)
                                    Spacer()
                                    Button("不是此人") { detail.rejectVoice(item); results.removeAll { $0.id == item.id } }
                                    Button("确认这 \(item.selected(confirmed).count) 段") {
                                        Task {
                                            if await detail.acceptVoice(item, confirmed: confirmed) {
                                                results.removeAll { $0.id == item.id }
                                                changed()
                                            } else { notice = "标注或声纹已变化，请重新识别。" }
                                        }
                                    }.buttonStyle(.borderedProminent)
                                }
                                ForEach(item.matches) { turn in
                                    HStack(alignment: .top) {
                                        Button(MeetingDisplayFormat.timecode(turn.startTime), systemImage: "play.circle") {
                                            player.playExcerpt(start: turn.startTime, end: min(turn.endTime,turn.startTime+20))
                                        }.buttonStyle(.borderless)
                                        if item.supportedIDs.contains(turn.id) {
                                            Toggle("同组佐证", isOn: Binding(
                                                get: { confirmed.contains(turn.id) },
                                                set: { selected in
                                                    if selected { confirmed.insert(turn.id) }
                                                    else { confirmed.remove(turn.id) }
                                                }
                                            )).toggleStyle(.checkbox)
                                        }
                                        Text(turn.text).lineLimit(3)
                                    }
                                }
                            }.padding(6)
                        }
                    }
                }
            }
        }.padding(22).frame(width: 640,height: 480)
        .task {
            busy = true
            defer { busy = false }
            do {
                results = try await detail.familiarVoices(extended: true)
                if results.isEmpty { notice = "未找到一致的跨会议匹配。仅使用来自其他会议且能核实来源的样本。" }
            } catch VoiceprintError.disabled { notice = "请先在转录的说话人菜单中启用本机姓名建议，并征得同意后录入样本。" }
            catch is CancellationError { }
            catch { notice = "暂时无法完成本机比对，请检查录音和说话人模型。" }
        }.onDisappear { player.stopExcerpt() }
    }
}
