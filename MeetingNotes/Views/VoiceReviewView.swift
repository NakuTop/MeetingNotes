import SwiftUI

struct VoiceReviewView: View {
    @Bindable var panel: VoiceprintPanelModel
    @Bindable var review: VoiceReviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var testing = false
    @State private var discard: VoiceSampleInfo?
    @State private var removal: (VoiceprintProfileSummary, VoiceSampleInfo)?
    @State private var showClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("回听与核对").font(.title2.bold())
                Spacer()
                Picker("查看", selection: $testing) {
                    Text("已录样本").tag(false)
                    Text("跨会议盲听").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 225)
                    .disabled(review.running || panel.isWorking)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(panel.isWorking)
            }
            Divider()
            if testing {
                testControls
                HStack(alignment: .top, spacing: 16) {
                    samples.frame(width: 224)
                    Divider()
                    testList
                }
            } else {
                HStack {
                    let all = panel.profiles.flatMap(\.samples)
                    Text("\(panel.profiles.count) 人 · \(all.count) 段 · \(all.filter(\.manual).count) 段手动")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if panel.undoToken != nil {
                        Button("撤销上次声纹更新", systemImage: "arrow.uturn.backward") { panel.undoLearning() }
                            .disabled(panel.isWorking)
                    }
                }
                samples
                if let message = panel.message { Text(message).font(.callout).foregroundStyle(.secondary) }
            }
            if let notice = review.playbackNotice { Text(notice).foregroundStyle(.secondary) }
        }
        .padding(22).frame(width: 804, height: 584)
        .onAppear { review.prepare(profiles: panel.profiles) }
        .onDisappear { review.reset() }
        .onChange(of: testing) { _,_ in review.stop() }
        .onChange(of: panel.profiles) { _,profiles in review.prepare(profiles: profiles) }
        .onChange(of: panel.enabled) { _,value in if !value { review.reset(); dismiss() } }
        .confirmationDialog("移除所选的声纹样本？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { pair in
            Button("移除样本", role: .destructive) { review.stop(); panel.remove(pair.1, from: pair.0) }
            Button("取消", role: .cancel) {}
        } message: { pair in
            Text(pair.1.manual ? "保留自动识别样本和会议。" : "同时移除对应独立原声。若这是最后一段声纹，请先清理此人的其他原声和手动样本。")
        }
        .confirmationDialog("删除这段独立原声？", isPresented: Binding(
            get: { discard != nil }, set: { if !$0 { discard = nil } }
        ), presenting: discard) { clip in
            Button("删除原声", role: .destructive) { review.stop(); panel.removeOriginal(clip.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("会移除这段原声和由它重建的特征，保留原有声纹和会议。")
        }
        .confirmationDialog("清除本轮判断和结果？", isPresented: $showClear) {
            Button("清除本轮", role: .destructive) { review.reset() }
            Button("取消", role: .cancel) {}
        }
    }

    private var samples: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if testing {
                    Text("对照原声").font(.headline)
                    Text("仅列出其他会议的有来源样本。").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(panel.profiles) { person in
                    let available = testing ? person.references(excluding: review.target) : person.samples
                    let originals = testing ? person.originals.filter {
                        $0.source?.meetingKey != review.target.map { ProjectHash.key("voice-source", $0.uuidString) }
                    } : person.originals
                    if !available.isEmpty || !originals.isEmpty {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(person.name).font(.headline).lineLimit(1)
                                    Spacer()
                                    Text(testing ? "对照" : person.bankDescription).font(.caption).foregroundStyle(.secondary)
                                }
                                if !originals.isEmpty {
                                    DisclosureGroup("独立原声 · \(originals.count) 段") {
                                        ForEach(originals) { clip in
                                            if let source = clip.source {
                                                HStack {
                                                    listen(clip.id, source)
                                                    Text("\(Int(clip.seconds)) 秒").foregroundStyle(.secondary)
                                                    Spacer()
                                                    if !testing {
                                                        Button("删除原声", role: .destructive) { discard = clip }
                                                            .disabled(panel.isWorking)
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                ForEach(available) { sample in
                                    HStack(spacing: 8) {
                                        if let source = sample.source, let meeting = review.sourceMeeting(source) {
                                            listen(sample.id, source)
                                            VStack(alignment: .leading, spacing: 3) {
                                                if !testing { Text(meeting.title).lineLimit(1) }
                                                Text(meeting.startedAt.formatted(.dateTime.month().day().hour().minute()))
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                            if !testing {
                                                Text(sample.typeLabel)
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                        } else if let source = sample.source, originals.contains(where: { $0.source == source }) {
                                            listen(sample.id, source)
                                            Text("已独立保存").font(.caption).foregroundStyle(.secondary)
                                        } else {
                                            Text(sample.source == nil ? "旧样本没有录音位置" : "原会议已不可用")
                                                .font(.callout).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                        if !testing {
                                            Button("移除", role: .destructive) { removal = (person,sample) }
                                                .buttonStyle(.borderless).disabled(panel.isWorking)
                                        }
                                    }
                                }
                            }.padding(5)
                        }
                    }
                }
                if panel.profiles.isEmpty { Text("暂无录入样本").foregroundStyle(.secondary) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func listen(_ id: UUID, _ source: VoiceSampleSource) -> some View {
        let playing = review.playing == id
        let time = MeetingDisplayFormat.timecode(Double(source.startMS)/1000)
        return Button(time, systemImage: playing ? "stop.circle.fill" : "play.circle.fill") {
            review.play(id, source: source)
        }.monospacedDigit().buttonStyle(.borderless).fixedSize()
            .help(playing ? "停止" : "回听 \(time) 开始的片段")
    }

    private var testControls: some View {
        HStack {
            Picker("会议",selection: $review.target) {
                ForEach(review.meetings) { item in
                    Text("\(item.startedAt.formatted(.dateTime.month().day().hour().minute())) · \(item.title)")
                        .lineLimit(1).tag(Optional(item.id))
                }
            }
            .disabled(review.running || !review.clips.isEmpty)
            Toggle("扩展抽样",isOn: $review.extended).disabled(review.running || !review.clips.isEmpty)
                .help("每组先检查最多 3 段，开启后再从其他时段选取最多 10 段。")
            if review.running {
                Button("取消") { review.reset() }
            } else if !review.clips.isEmpty {
                Button("结束本轮") {
                    if review.decisions.isEmpty { review.reset() } else { showClear = true }
                }
            } else {
                Button("开始核对") { review.start() }.buttonStyle(.borderedProminent)
                    .disabled(review.target == nil || !panel.enabled)
            }
        }
    }

    @ViewBuilder private var testList: some View {
        VStack(alignment: .leading, spacing: 10) {
            if review.running {
                ProgressView(value: Double(review.scanned), total: Double(max(1,review.total)))
                Text("正在本机比对 \(review.scanned) / \(review.total)").foregroundStyle(.secondary)
            } else if review.clips.isEmpty {
                Text(review.notice ?? "先选一场会议，再回听右侧发言。选择实际说话人后才显示模型建议。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                let stats = review.stats
                HStack {
                    Text("已判断 \(stats.checked)/\(review.clips.count)").font(.headline)
                    if let rate = stats.knownAccuracy {
                        Text("库内认对率 \(rate.formatted(.percent.precision(.fractionLength(1))))")
                            .monospacedDigit().foregroundStyle(.tint)
                    }
                    Spacer()
                    Text("音质筛除 \(review.scanned - review.clips.count) 段").foregroundStyle(.secondary)
                }
                Text("库内认对 \(stats.correct)/\(stats.known) · 认错 \(stats.wrong) · 漏认 \(stats.missing) · 名单外误认 \(stats.outside)/\(stats.outside + stats.rejected)")
                    .monospacedDigit().font(.callout)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(review.clips) { clip in
                            HStack {
                                listen(clip.id,clip.source)
                                Spacer()
                                Menu {
                                    ForEach(panel.profiles.filter { review.eligible.contains($0.id) }) { p in
                                        Button(p.name) { review.judge(clip.id, as: .known(p.id)) }
                                    }
                                    Button("不在对照名单中") { review.judge(clip.id, as: .other) }
                                    Button("暂不确定") { review.judge(clip.id, as: nil) }
                                } label: {
                                    Text(actual(clip)).lineLimit(1)
                                }.frame(width: 148)
                                Text(result(clip)).lineLimit(3).fixedSize(horizontal: false, vertical: true).frame(width: 148,alignment: .leading)
                                    .foregroundStyle(.secondary).help(result(clip))
                            }
                            Divider()
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            Text("判断只用于本轮统计。关闭窗口后清除，不改转录和声纹。").font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func actual(_ clip: VoiceReviewClip) -> String {
        switch review.decisions[clip.id] {
        case .known(let id): panel.profiles.first { $0.id == id }?.name ?? "已选"
        case .other: "名单外"
        case nil: "实际说话人"
        }
    }
    private func result(_ clip: VoiceReviewClip) -> String {
        guard let choice = review.decisions[clip.id] else { return "建议已隐藏" }
        guard let id = clip.prediction else {
            let message = choice == .other ? "正确拒识" : "未给建议"
            let names = panel.profiles.filter { clip.alternatives.contains($0.id) }.map(\.name)
            return names.count == 2 ? message + " · 声音相近 " + names.joined(separator: " / ") : message
        }
        let predicted = panel.profiles.first { $0.id == id }?.name ?? "已移除"
        let result = choice == .known(id) ? "认对 · \(predicted)" : "误认 · \(predicted)"
        return clip.groupSupported ? result + " · 同组佐证" : result
    }
}
