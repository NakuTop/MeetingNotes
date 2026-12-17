import SwiftUI

struct VoiceLearningView: View {
    @Bindable var model: VoiceLearningModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmBatch = false
    var startAcross = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(model.title).font(.title2.bold())
                Spacer()
                if let id = model.target { options(id).disabled(model.busy) }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.saving)
            }
            Picker("会议", selection: Binding(get: { model.crossMeeting ? nil : model.target }, set: { id in
                if let id { model.load(id) }
                else if let id = model.target { model.load(id, across: true) }
            })) {
                Text("跨会议补样 · 最近 12 场").tag(Optional<UUID>.none)
                ForEach(model.playback.meetings) { item in
                    Text("\(item.startedAt.formatted(date: .numeric, time: .shortened))　\(item.title)")
                        .lineLimit(1).tag(Optional(item.id))
                }
            }.labelsHidden().disabled(model.saving)
            if model.busy {
                if model.saving { ProgressView("正在保存…").controlSize(.small) }
                else {
                    HStack {
                        ProgressView("正在挑选清晰发言　\(model.progress) / \(model.total)",
                                     value: Double(model.progress), total: Double(max(1, model.total)))
                        Button("停止") { model.cancel() }
                    }
                }
            } else if let card = model.current {
                question(card)
            } else if let card = model.comparison {
                comparison(card)
            } else if !model.automatic.isEmpty {
                ForEach(model.automatic) { card in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(card.question.label ?? "").font(.headline).textSelection(.enabled)
                        HStack {
                            Button(model.comparisonTime(card.question.source),
                                   systemImage: model.playback.playing == card.id ? "stop.circle" : "play.circle") {
                                model.listen(card)
                            }.buttonStyle(.borderless)
                            let others = model.alternates(for: card)
                            if !others.isEmpty {
                                Menu("换一段") {
                                    ForEach(others) { other in
                                        Button(model.comparisonTime(other.question.source)) {
                                            model.replace(card, with: other)
                                        }
                                    }
                                }.fixedSize()
                            }
                        }
                    }
                }
                if model.consent {
                    Button("确认补样…") { confirmBatch = true }.keyboardShortcut(.defaultAction)
                } else {
                    Text("在声纹库选择「识别并记住」后可补样。").font(.callout).foregroundStyle(.secondary)
                }
            } else if let id = model.target {
                Button("继续筛选", systemImage: "waveform") { model.load(id, across: model.crossMeeting) }
            }
            if let message = model.playback.playbackNotice ?? model.notice {
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.recovery != nil && model.enabled {
                Button("查找单人片段…", systemImage: "waveform") { model.recoveryOpen = true }
                    .buttonStyle(.link).disabled(model.busy)
            }
            if model.canUndo != nil {
                Button("撤销声纹更新", systemImage: "arrow.uturn.backward") { model.undo() }
                    .buttonStyle(.link).disabled(model.busy)
            }
        }
        .padding(24).frame(width: 516)
        .onAppear { model.prepare(across: startAcross) }
        .onDisappear { model.cancel() }
        .onChange(of: model.enabled) { _, on in if !on { model.cancel(); dismiss() } }
        .sheet(isPresented: $model.recoveryOpen, onDismiss: model.closeRecovery) {
            if let recovery = model.recovery { VoiceClipRecoveryView(model: recovery) }
        }
        .interactiveDismissDisabled(model.saving)
        .manualVoiceConfirmation(offer: $model.manualOffer, save: model.keepManual,
                                 label: { model.labelOnly(confirmed: true) }, allowsLabel: model.comparison == nil)
        .confirmationDialog("为以下已标注的人自动补样？", isPresented: $confirmBatch, titleVisibility: .visible) {
            Button("补充 \(model.automatic.count) 段") { model.addAutomatic() }.disabled(!model.consent)
        } message: {
            Text(model.automatic.map { item in
                (item.verified?.label ?? "") + "　" + model.comparisonTime(item.question.source)
            }.joined(separator: "\n") + "\n每人一段。只更新本机加密声纹库，保留原转录。")
        }
    }

    private func options(_ id: UUID) -> some View {
        Menu {
            if model.current != nil {
                if model.consent && !model.answer.isEmpty {
                    Button("仅保存声纹") { model.addOne(confirmed: true) }
                }
                Button("这组明天再问") { model.skip(later: true) }
                Divider()
            }
            if model.canSubmitBatch && (model.current != nil || model.comparison != nil) {
                Button("已标注 · 补充 \(model.automatic.count) 人…") { confirmBatch = true }
            }
            Button("重新筛选") { model.load(id, across: model.crossMeeting) }
            if !model.crossMeeting { Button("深入筛选本场") { model.load(id, deep: true) } }
            Button("包括稍后处理的发言") { model.load(id, includeDeferred: true, across: model.crossMeeting) }
        } label: {
            Label("更多选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    @ViewBuilder private func comparison(_ card: VoiceAnswerCard) -> some View {
        if let check = model.check, let label = card.question.label {
            Text("「\(label)」的这段声音和另两段不同").font(.headline)
            HStack {
                Button(model.comparisonTime(card.question.source),
                       systemImage: model.playback.playing == card.id ? "stop.circle" : "play.circle") {
                    model.listen(card)
                }.buttonStyle(.borderless).monospacedDigit()
                Spacer()
                Menu("对照另两段") {
                    ForEach(check.retained) { item in
                        Button(model.comparisonTime(item.question.source)) { model.listen(item) }
                    }
                }.fixedSize()
            }
            HStack {
                Spacer()
                Button(check.replacement == nil ? "只跳过这段" : "只换这段") { model.skipComparison() }
                if model.consent {
                    Button(model.compared ? "确认是本人并补样" : "请先回听这段") { model.saveComparison() }
                        .disabled(!model.compared)
                }
            }
        } else if let label = card.question.label, let ref = model.reference, let source = ref.source {
            Text("两段都是「\(label)」的声音吗？").font(.headline).textSelection(.enabled)
            VStack(alignment: .leading, spacing: 10) {
                Button("待补样　" + model.comparisonTime(card.question.source),
                       systemImage: model.playback.playing == card.id ? "stop.circle" : "play.circle") {
                    model.listen(card)
                }
                Button("已录入　" + model.comparisonTime(source),
                       systemImage: model.playback.playing == ref.id ? "stop.circle" : "play.circle") {
                    model.playback.play(ref.id, source: source)
                }
            }.buttonStyle(.borderless).monospacedDigit()
            HStack {
                if !model.consent { Text("在声纹库开启记忆后可补样。").font(.caption) }
                Spacer()
                Button("跳过") { model.skipComparison() }
                Button(model.compared ? "确认并补样" : "请先回听两段") { model.saveComparison() }
                    .disabled(!model.compared || !model.consent)
            }
        }
    }

    @ViewBuilder private func question(_ card: VoiceAnswerCard) -> some View {
        let q = card.question
        HStack(alignment: .top, spacing: 12) {
            Button(MeetingDisplayFormat.timecode(q.turn.startTime),
                   systemImage: model.playback.playing == card.id ? "stop.circle.fill" : "play.circle.fill") {
                model.listen(card)
            }.controlSize(.large).buttonStyle(.borderless).monospacedDigit()
            Text(q.turn.text).lineLimit(3).help(q.turn.text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        if model.heard {
            if !card.alternatives.isEmpty {
                Text("两人声音相近，请对照原声。").foregroundStyle(.secondary)
            } else if let suggested = model.profiles.first(where: { $0.id == card.suggestion }) {
                Text("可能是 \(suggested.name)，请核对。").foregroundStyle(.secondary)
            } else if let hint = model.profiles.first(where: { $0.id == card.reviewHint }) {
                Text("与 \(hint.name) 的手动样本相近，请核对。").foregroundStyle(.secondary)
            }
        }
        if q.groupCount > q.turn.transcriptIDs.count {
            Picker("标注范围", selection: $model.wholeGroup) {
                Text("仅此段").tag(false)
                Text("本场整组 · \(q.groupCount) 条").tag(true)
            }.pickerStyle(.segmented)
        }
        HStack {
            if !model.profiles.isEmpty {
                Menu(model.creating ? "新说话人" : model.person?.name ?? "选择姓名") {
                    ForEach(model.profiles) { person in
                        Button(person.name + (card.alternatives.contains(person.id) && model.heard ? " · 相近" : "")) {
                            model.chosen = person.id
                            model.creating = false
                            model.consent = false
                        }
                    }
                    Divider()
                    Button("新说话人…") { model.chosen = nil; model.creating = true; model.consent = false }
                }.frame(width: 175)
            }
            if model.creating || model.profiles.isEmpty {
                TextField("输入姓名", text: $model.newName).textFieldStyle(.roundedBorder)
                    .onChange(of: model.newName) { _, _ in model.creating = true; model.consent = false }
            } else if let person = model.person {
                let outside = model.references(for: person, card: card)
                let available = outside.isEmpty ? person.samples.filter {
                    !$0.manual && !$0.reserve && model.playback.sourceMeeting($0.source) != nil
                } : outside
                if let sample = available.first, let source = sample.source {
                    Button("对照原声", systemImage: model.playback.playing == sample.id ? "stop.fill" : "waveform") {
                        model.playback.play(sample.id, source: source)
                    }.buttonStyle(.borderless)
                    if available.count > 1 {
                        Menu {
                            ForEach(available) { item in
                                if let s = item.source {
                                    Button(model.comparisonTime(s)) {
                                        model.playback.play(item.id, source: s)
                                    }
                                }
                            }
                        } label: {
                            Label("更多对照样本", systemImage: "chevron.down").labelStyle(.iconOnly)
                        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }
                }
            }
        }
        HStack {
            Spacer()
            Button(model.consent ? "标注\(model.scope)并记住" : "标注\(model.scope)") {
                if model.consent { model.addOne(confirmed: true, mark: true) }
                else { model.labelOnly(confirmed: true) }
            }.disabled(model.answer.isEmpty).buttonStyle(.borderedProminent)
            Button("跳过") { model.skip(later: false) }.help("以后不再提示这段")
        }
    }
}
