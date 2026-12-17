import SwiftUI

struct RemovalSelection: Identifiable {
    let id: UUID
}

struct MeetingRemovalSheet: View {
    @Bindable var model: MeetingLibraryViewModel
    let meeting: MeetingRecord
    @Environment(\.dismiss) private var dismiss
    @State private var mode = MeetingLibraryViewModel.Removal.keepVoices
    @State private var impact: VoiceImpact?
    @State private var warning = ""
    @State private var result = ""
    @State private var checking = true
    @State private var confirming = false
    @State private var work: Task<Void,Never>?
    @State private var finished = 0
    @State private var total = 0

    private var busy: Bool { work != nil }
    private var cannotPurge: Bool { mode == .purge && impact?.blocked.isEmpty != true }
    private var canUseAudio: Bool {
        !meeting.audioRemoved && meeting.endedAt != nil && !meeting.state.blocksCaptureSettingsChanges
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("删除哪些内容？").font(.title2.bold())
            Text(meeting.title).font(.headline).lineLimit(2)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(MeetingLibraryViewModel.Removal.allCases, id: \.self) { option in
                    if option != .audioOnly || canUseAudio {
                        Button { mode = option } label: {
                            HStack(spacing: 11) {
                                Image(systemName: mode == option ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(mode == option ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.rawValue).fontWeight(.medium)
                                    Text(detail(option)).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                            }.padding(10).contentShape(Rectangle())
                                .background(mode == option ? Color.accentColor.opacity(0.09) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(mode == option ? .isSelected : [])
                            .disabled(busy || (option == .purge && impact == nil))
                    }
                }
            }
            Divider()
            if checking {
                HStack { ProgressView().controlSize(.small); Text("检查本场声纹…") }
            } else if let impact {
                HStack {
                    Text("本场 · \(impact.sampleCount) 段声纹 · \(impact.clipCount) 段独立原声")
                        .fontWeight(.medium)
                    Spacer()
                    if mode != .purge && model.preservation?.allowed == true && impact.available && canUseAudio {
                        if busy {
                            Button("停止") { work?.cancel() }
                        } else {
                            Button("智能留样") { collect() }
                                .help("核对已标注的清晰发言，只为库中同名、双模型通过的人保存独立原声。")
                        }
                    }
                }
                if busy { ProgressView(value: Double(finished), total: Double(max(total, 1))) }
                if mode == .purge {
                    names("将失去最后一段识别样本", impact.losesIdentity)
                    names("仍有其他识别样本", impact.remainingVoices)
                    if impact.missingSources > 0 {
                        Text("\(impact.missingSources) 段旧声纹没有来源，会保留。可到声纹库按人删除。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if !impact.blocked.isEmpty {
                        Text("其他会议的原声或手动样本仍依赖这些人的最后一段声纹，请先在声纹库核对。")
                            .font(.callout).foregroundStyle(.orange)
                        names("需先核对", impact.blocked)
                    }
                } else {
                    names("仅有姓名", impact.withoutVoice)
                    names("还没有独立原声", impact.withoutRecording)
                }
            }
            if !warning.isEmpty { Text(warning).font(.callout).foregroundStyle(.orange) }
            if !result.isEmpty { Text(result).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Spacer()
                Button("继续…", role: .destructive) { confirming = true }
                    .disabled(checking || busy || cannotPurge)
            }
        }.padding(23).frame(width: 486)
            .task { await refresh() }
            .interactiveDismissDisabled(busy)
            .onDisappear { work?.cancel() }
            .confirmationDialog(mode.rawValue + "？", isPresented: $confirming, titleVisibility: .visible) {
                Button(mode.rawValue, role: .destructive) {
                    let id = meeting.id, action = mode, snapshot = impact
                    dismiss()
                    Task { await model.deleteMeeting(id: id, mode: action, preview: snapshot) }
                }.accessibilityIdentifier("meeting.delete.confirm")
                Button("取消", role: .cancel) {}
            } message: {
                Text((meeting.endedAt == nil ? "录音会停止。" : "") + detail(mode) + " 此操作无法撤销。已有 Notion 页面不受影响。")
            }
    }

    private func detail(_ action: MeetingLibraryViewModel.Removal) -> String {
        switch action {
        case .audioOnly: "保留文字、纪要、截图、声纹和已存原声。"
        case .keepVoices: "移除本地会议内容，保留声纹和已存原声。"
        case .purge: "一并移除能追溯到本场的声纹和原声，保留其他会议的资料。"
        }
    }

    @ViewBuilder private func names(_ title: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            Text(title + " · " + values.joined(separator: "、")).font(.callout)
                .lineLimit(3).help(values.joined(separator: "、")).foregroundStyle(.secondary)
        }
    }

    private func refresh() async {
        checking = true
        defer { checking = false }
        do {
            impact = try await model.preservation?.inspect(meeting)
        } catch {
            impact = nil
            warning = "声纹库不可用。暂时只能保留已有声纹，未留样的原声会随录音删除。"
        }
    }

    private func collect() {
        guard let service = model.preservation, work == nil else { return }
        result = ""
        warning = ""
        work = Task {
            defer { work = nil }
            do {
                let count = try await service.collect(meeting) { finished = $0; total = $1 }
                result = count == 0 ? "未找到新的可靠样本，会议已保留。" : "已加密留样 \(count) 段，可直接关闭此窗口。"
            } catch is CancellationError { result = "已停止，已留样的片段仍保留。" }
            catch { warning = "未完成留样，请先核对原录音和声纹库。" }
            await refresh()
        }
    }
}
