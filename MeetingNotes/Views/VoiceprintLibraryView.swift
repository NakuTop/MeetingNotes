import SwiftUI

struct VoiceprintLibraryView: View {
    @Bindable var model: VoiceprintPanelModel
    var listen: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsDeletion = false
    @State private var removing: VoiceprintProfileSummary?
    @State private var confirmsMove = false
    @State private var reviewing = false
    @State private var learning = false
    @State private var across = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(model.selection == nil ? "声纹库" : "标注说话人")
                    .font(.title2.weight(.semibold))
                Spacer()
                if model.confirmedLabel == nil { options.disabled(model.isWorking) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(model.isWorking)
            }
            if let selection = model.selection {
                if let label = model.confirmedLabel {
                    Label(label, systemImage: "checkmark.circle.fill").font(.headline).textSelection(.enabled)
                } else {
                    editor(selection)
                }
            } else {
                library
            }
            if model.isWorking {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在本机处理…")
                    Spacer()
                    Button("取消") { model.cancel() }
                }
            }
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.recovery != nil && model.enabled {
                Button("查找单人片段…", systemImage: "waveform") { model.recoveryOpen = true }
                    .buttonStyle(.link)
            }
            if model.undoToken != nil {
                Button("撤销声纹更新", systemImage: "arrow.uturn.backward") { model.undoLearning() }
                    .buttonStyle(.link).disabled(model.isWorking)
            }
        }
        .padding(24).frame(width: 484)
        .task { model.load() }
        .onDisappear { model.cancel() }
        .sheet(isPresented: $model.recoveryOpen, onDismiss: model.closeRecovery) {
            if let recovery = model.recovery { VoiceClipRecoveryView(model: recovery) }
        }
        .interactiveDismissDisabled(model.isWorking)
        .sheet(isPresented: $learning, onDismiss: { model.load() }) {
            if let inbox = model.learning { VoiceLearningView(model: inbox, startAcross: across) }
        }
        .sheet(isPresented: $reviewing) {
            if let audit = model.audit { VoiceReviewView(panel: model, review: audit) }
        }
        .confirmationDialog("删除全部本机声纹？", isPresented: $confirmsDeletion, titleVisibility: .visible) {
            Button("删除全部声纹", role: .destructive) { model.deleteAll() }
        } message: {
            Text("同时清除独立原声。会议录音、转录和已确认的姓名将保留。")
        }
        .confirmationDialog("删除「\(removing?.name ?? "")」的声纹和原声？",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { profile in
            Button("删除声纹和原声", role: .destructive) { model.delete(profile) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("保留会议录音和已标注的姓名。此操作无法撤销。")
        }
        .confirmationDialog("将这段声音从「\(model.previousOwner ?? "")」移给「\(model.trimmedName)」？",
                            isPresented: $confirmsMove, titleVisibility: .visible) {
            Button("移走原样本并标注", role: .destructive) { model.correctAndLearn(moving: true) }
            Button("只标注姓名") { model.labelOnly() }
        }
        .manualVoiceConfirmation(offer: $model.manualOffer, save: model.keepManual, label: model.labelOnly)
    }

    private var options: some View {
        Menu {
            if let selection = model.selection {
                if model.enabled {
                    Button("查找相似声音") { model.match() }.disabled(!selection.canMatch)
                    Button("仅保存声纹") { model.enroll(voiceOnly: true) }
                        .disabled(!selection.canEnroll || selection.end - selection.start < 5 ||
                                  !model.enrollmentConsent || model.trimmedName.isEmpty)
                }
            } else if model.learning != nil {
                Button("确认说话人") { across = false; learning = true }.disabled(!model.enabled)
            }
            if model.audit != nil && model.selection != nil {
                Button("回听与核对") { reviewing = true }.disabled(!model.enabled || model.profiles.isEmpty)
            }
            if model.selection == nil {
                if model.enabled && model.rememberVoices && model.profiles.contains(where: { !$0.originals.isEmpty }) {
                    Button("从独立原声重建声纹") { model.rebuildOriginals() }
                    Divider()
                }
                Button("删除全部声纹…", role: .destructive) { confirmsDeletion = true }
                    .disabled(model.profiles.isEmpty)
            }
        } label: {
            Label("更多选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    @ViewBuilder private func editor(_ clip: VoiceprintSelection) -> some View {
        let usable = clip.canEnroll && clip.end - clip.start >= 5
        let remember = usable && model.enabled && model.enrollmentConsent
        if let label = model.groupLabel {
            Picker("标注范围", selection: $model.applyNameToGroup) {
                Text("仅此段").tag(false)
                Text("本场整组 · \(model.groupSize) 条").tag(true)
            }.pickerStyle(.segmented).disabled(model.isWorking)
            if model.appliesToGroup {
                Text(model.priorLabel.map { "本组已有片段标为「\($0)」。请确认其余发言是否也是同一人。" }
                     ?? "修改「\(label)」在本场的姓名。其他组不变。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        if let listen, clip.canListen {
            Button("回听 \(MeetingDisplayFormat.timecode(clip.start))", systemImage: "play.circle", action: listen)
                .buttonStyle(.borderless)
        }
        HStack {
            TextField("输入姓名", text: $model.enrollmentName).textFieldStyle(.roundedBorder)
                .controlSize(.large)
            if !model.profiles.isEmpty {
                Menu("已有姓名") {
                    ForEach(model.profiles) { person in
                        Button(person.name) { model.enrollmentName = person.name }
                    }
                }.fixedSize()
            }
        }.disabled(model.isWorking)
        if let suggested = model.suggestion {
            Button("填入建议姓名 · \(suggested.name)") { model.enrollmentName = suggested.name }
                .buttonStyle(.link)
        }
        if !usable && clip.canListen {
            Text("这段不适合保存声纹，可以直接标注姓名。").foregroundStyle(.secondary)
        }
        HStack {
            if remember {
                Button("只标姓名") { model.labelOnly() }
                    .buttonStyle(.link).disabled(model.isWorking || model.trimmedName.isEmpty)
            }
            Spacer()
            Button(remember ? (model.appliesToGroup ? "标注整组并记住" : "标注并记住") : (model.appliesToGroup ? "确认整组姓名" : "确认本段姓名")) {
                if !remember { model.labelOnly() }
                else if let owner = model.previousOwner,
                        owner.localizedCaseInsensitiveCompare(model.trimmedName) != .orderedSame {
                    confirmsMove = true
                } else { model.correctAndLearn() }
            }
            .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            .disabled(model.isWorking || model.trimmedName.isEmpty)
        }
    }

    private enum MemoryMode { case off, match, remember }

    private var mode: Binding<MemoryMode> {
        Binding(get: { !model.enabled ? .off : (model.rememberVoices ? .remember : .match) },
                set: { choice in
                    if model.enabled != (choice != .off) { model.setEnabled(choice != .off) }
                    model.rememberVoices = choice == .remember
                })
    }

    @ViewBuilder private var library: some View {
        Picker("本机声纹", selection: mode) {
            Text("关闭").tag(MemoryMode.off)
            Text("仅识别").tag(MemoryMode.match)
            Text("识别并记住").tag(MemoryMode.remember)
        }.pickerStyle(.segmented).labelsHidden().disabled(model.isWorking)
        Text(model.rememberVoices && model.enabled ?
             "只为已获同意的人留样。每人最多加密保存 5 分钟原声。" :
             "停止新增样本，已存的声纹和原声会保留。")
            .font(.callout).foregroundStyle(.secondary)
        if !model.profiles.isEmpty {
            HStack {
                Text("\(model.profiles.count) 位说话人").font(.headline)
                Spacer()
                if model.learning != nil && model.enabled && model.rememberVoices {
                    Button("跨会议补样") { across = true; learning = true }.disabled(model.isWorking)
                }
                if model.audit != nil && model.enabled {
                    Button("回听与核对", systemImage: "waveform") { reviewing = true }
                        .disabled(model.isWorking).accessibilityIdentifier("voice.audit")
                }
            }
        }
        ScrollView {
            if model.profiles.isEmpty && !model.isWorking {
                Text(model.rememberVoices && model.enabled ? "在转录中标注说话人后，清晰的样本会出现在这里。" : "声纹库为空")
                    .foregroundStyle(.secondary).padding(.vertical, 20)
            }
            ForEach(model.profiles) { profile in
                Divider()
                HStack {
                    Image(systemName: "person.wave.2").foregroundStyle(.secondary).frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name).fontWeight(.medium).lineLimit(1).help(profile.name)
                        Text(profile.bankDescription).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !profile.originals.isEmpty {
                        let seconds = Int(profile.originals.reduce(0.0) { $0 + $1.seconds })
                        Text("原声 \(MeetingDisplayFormat.timecode(Double(seconds)))")
                            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Menu {
                        Button("删除此人的声纹和原声…", role: .destructive) { removing = profile }
                    } label: {
                        Label("管理\(profile.name)", systemImage: "ellipsis").labelStyle(.iconOnly)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(model.isWorking)
                }.padding(.vertical, 5)
            }
        }.frame(height: 220)
    }
}

extension View {
    func manualVoiceConfirmation(offer: Binding<ManualVoiceOffer?>,
                                 save: @escaping (ManualVoiceOffer) -> Void,
                                 label: @escaping () -> Void, allowsLabel: Bool = true) -> some View {
        alert("确认是「\(offer.wrappedValue?.name ?? "")」的声音吗？",
              isPresented: Binding(get: { offer.wrappedValue != nil },
                                   set: { if !$0 { offer.wrappedValue = nil } }),
              presenting: offer.wrappedValue) { item in
            Button("仍然录入") { save(item) }
            if allowsLabel { Button("只标注姓名") { label() } }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text(item.explanation)
        }
    }
}

struct VoiceClipRecoveryView: View {
    @Bindable var model: VoiceClipRecovery
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("核对「\(model.name)」的声音").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
            }
            if model.busy {
                ProgressView("正在本机处理…").controlSize(.small)
            } else if let item = model.excerpt {
                let s = item.source
                HStack {
                    Button("\(MeetingDisplayFormat.timecode(Double(s.startMS)/1000)) – \(MeetingDisplayFormat.timecode(Double(s.endMS)/1000))",
                           systemImage: model.playback?.playing == item.id ? "stop.circle" : "play.circle") {
                        model.listen()
                    }.buttonStyle(.borderless).monospacedDigit()
                    Spacer()
                    if model.canAdvance { Button("换一段") { model.findNext() } }
                    Button("确认并记住") { model.confirm(item, consent: true) }
                }
                Text("请先听这几秒，只在确定是本人单独讲话时确认。").font(.callout).foregroundStyle(.secondary)
            }
            if let message = model.playback?.playbackNotice ?? model.notice {
                Text(message).foregroundStyle(.secondary)
            }
        }
        .frame(width: 410).padding(22)
        .task { if model.excerpt == nil && !model.exhausted { model.findNext() } }
        .interactiveDismissDisabled(model.busy)
        .onDisappear { model.cancel() }
        .onChange(of: model.saved) { _, token in if token != nil { dismiss() } }
        .alert("仍要录入「\(model.name)」的声音吗？", isPresented: Binding(
            get: { model.manualOffer != nil }, set: { if !$0 { model.manualOffer = nil } }
        ), presenting: model.manualOffer) { offer in
            Button("仍然录入") { model.keepManual(offer) }
            Button("取消", role: .cancel) {}
        } message: { offer in Text(offer.explanation) }
    }
}
