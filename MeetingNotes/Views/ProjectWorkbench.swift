import SwiftUI
import AppKit

struct ProjectPicker: View {
    @Bindable var store = MeetingProjects.shared
    var isSidebar = false
    var body: some View {
        Picker("项目", selection: $store.active) {
            Text(isSidebar ? "全部会议" : "未分组会议").tag(nil as UUID?)
            ForEach(store.projects) { Text($0.name).tag(Optional($0.id)) }
        }
    }
}

private struct ProjectMeetingCount: View {
    let library: MeetingLibraryViewModel
    let store: MeetingProjects

    var body: some View {
        let project = store.active
        let count = library.meetings.count { store.project(of: $0.id) == project }
        Text("\(count) 场").foregroundStyle(.secondary)
    }
}

struct ProjectWorkbench: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var library: MeetingLibraryViewModel
    @Bindable var player: MeetingAudioPlayerController
    @Bindable private var store = MeetingProjects.shared
    enum Page: String, CaseIterable { case brief = "会前准备", ask = "跨会议问答", terms = "专业词库", manage = "项目和资料" }
    @State private var page: Page = .brief
    @State private var name = ""
    @State private var preferred = ""
    @State private var heard = ""
    @State private var question = ""
    @State private var results: [ProjectSource] = []
    @State private var history: [ProjectSource] = []
    @State private var files: [String] = []
    @State private var checked = Set<String>()
    @State private var answer = ""
    @State private var followUp = ""
    @State private var info = ""
    @State private var preview = ""
    @State private var running: Task<Void, Never>?
    @State private var listening: Task<Void, Never>?
    @State private var includeDone = false
    @State private var showAll = false
    @State private var refresh = UUID()

    private var meetings: [MeetingRecord] {
        let project = store.active
        return library.meetings.filter { store.project(of: $0.id) == project }.sorted { $0.startedAt > $1.startedAt }
    }
    private var vocabulary: [ProjectTerm] { store.terms(in: store.active) }
    private var recent: [ProjectSource] {
        let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: Date()) ?? Date()
        return history.filter { (showAll || ($0.date ?? .distantPast) >= cutoff) && (includeDone || !$0.canComplete || !store.isDone($0)) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("会议项目").font(.title2.bold())
                ProjectPicker().labelsHidden().frame(maxWidth: 230).disabled(running != nil)
                ProjectMeetingCount(library: library, store: store)
                Spacer()
                if player.excerptEnd != nil { Button("停止回听") { player.stopExcerpt() } }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("", selection: $page) {
                ForEach(Page.allCases, id: \.self) { p in Text(p.rawValue).tag(p) }
            }.labelsHidden().pickerStyle(.segmented)
            if let error = store.error { Text(error).foregroundStyle(.orange) }
            if !info.isEmpty { Text(info).font(.callout).foregroundStyle(.secondary) }
            switch page {
            case .brief: preparation
            case .ask: search
            case .terms: glossary
            case .manage: manage
            }
            Spacer(minLength: 0)
        }
        .textFieldStyle(.roundedBorder).padding(22).frame(width: 790, height: 630)
        .onChange(of: store.active) { running?.cancel(); listening?.cancel(); player.stopExcerpt(); clear(); checked = []; files = []; question = ""; refresh = UUID() }
        .onChange(of: question) { if running == nil { clear() } }
        .onChange(of: checked) { clear() }
        .task(id: refresh) { await load() }
        .onDisappear {
            running?.cancel(); listening?.cancel(); player.stopExcerpt()
            if let old = library.selectedMeeting, old.endedAt != nil, old.id != player.meetingID {
                Task { await player.prepare(meetingID: old.id) }
            } else if library.selectedMeeting == nil { player.stop() }
        }
    }
    private var preparation: some View {
        let recent = self.recent
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("全部日期", isOn: $showAll).disabled(running != nil)
                Toggle("含已完成", isOn: $includeDone).disabled(running != nil)
                Spacer()
                Button("准备 AI 简报", systemImage: "sparkles") {
                    question = "为下一次会议整理议程，分为上次决定、待跟进事项、需要谁确认什么、风险和建议提问。不要把建议当作决定。"
                    page = .ask
                    prepare(brief: true)
                }
                .disabled(running != nil || (checked.isEmpty && !library.meetings.contains { store.project(of: $0.id) == store.active }))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    section(showAll ? "待跟进" : "近 60 天待跟进", recent.filter(\.canComplete))
                    section("前次决定", recent.filter { $0.kind == .decision })
                    section("摘要与笔记", recent.filter { $0.kind == .overview || $0.kind == .note })
                    if recent.isEmpty {
                        ContentUnavailableView("暂时没有可带入的事项", systemImage: "calendar",
                            description: Text("在“项目和资料”中加入会议，或直接从跨会议问答检索转录。"))
                    }
                }
            }
        }
    }
    @ViewBuilder private func section(_ title: String, _ refs: [ProjectSource]) -> some View {
        if !refs.isEmpty {
            Text(title).font(.headline)
            ForEach(refs.prefix(showAll ? refs.count : 8)) { ref in sourceRow(ref) }
        }
    }
    private var search: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("例如，上次讨论验收时还有哪些分歧？", text: $question, axis: .vertical)
                    .lineLimit(1...3).disabled(running != nil)
                Button("本地检索") { prepare(brief: false) }.disabled(question.isEmpty || running != nil)
                if running != nil {
                    ProgressView().controlSize(.small)
                    Button("取消") { running?.cancel() }
                }
            }
            if !answer.isEmpty {
                HStack {
                    TextField("沿用当前材料和回答追问…", text: $followUp).disabled(running != nil)
                    Button("发送追问") { ask(following: true) }
                        .disabled(running != nil || followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else if !preview.isEmpty {
                HStack {
                    Text("将向 OpenAI 发送问题、下方 \(results.count) 条摘录和 \(min(64,vocabulary.count)) 个术语。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("发送给 Codex") { ask() }.buttonStyle(.borderedProminent).disabled(running != nil)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !answer.isEmpty {
                        Text("Codex 回答").font(.headline)
                        Text(verbatim: answer).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                    if results.isEmpty && running == nil {
                        ContentUnavailableView("先检索，再决定是否发送", systemImage: "text.magnifyingglass",
                            description: Text("仅检索当前分组的转录、纪要、笔记和本次勾选的项目资料。"))
                    }
                    ForEach(Array(results.enumerated()), id: \.offset) { i, ref in sourceRow(ref, number: i+1) }
                }
            }
        }
    }
    private func sourceRow(_ ref: ProjectSource, number: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let n = number { Text("[M\(n)]").font(.callout.monospacedDigit()).foregroundStyle(.tint) }
                Text(ref.label).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if ref.canComplete && number == nil {
                    Button(store.isDone(ref) ? "恢复" : "标为完成") { store.toggle(ref) }
                }
                if ref.start != nil, ref.end != nil { Button("回听", systemImage: "play.circle") { play(ref) } }
                if let meeting = ref.meeting {
                    Button("打开") { library.select(meeting); dismiss() }
                }
            }.buttonStyle(.borderless)
            Text(verbatim: number == nil ? ref.text : String(ref.text.prefix(1000))).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
        }
    }
    private var glossary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("正确写法，如 PTCOG", text: $preferred)
                TextField("常见误写，可留空", text: $heard)
                Button("加入词库") {
                    if store.add(preferred: preferred, heard: heard, to: store.active) { preferred = ""; heard = ""; clear() }
                }.disabled(preferred.isEmpty || running != nil)
            }
            Text("正确写法将用于本项目之后的转写和文档生成。已有转录可在会议详情中预览替换。").foregroundStyle(.secondary)
            List(vocabulary) { term in
                HStack {
                    Text(term.preferred).fontWeight(.medium)
                    if !term.heard.isEmpty { Text("常见误写  \(term.heard)").foregroundStyle(.secondary) }
                    Spacer()
                    Button("移除", role: .destructive) { store.remove(term, from: store.active); clear() }.disabled(running != nil)
                }.padding(.vertical, 4)
            }
        }
    }
    private var manage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    TextField("新项目名称", text: $name)
                    Button("创建项目") { store.create(name); if store.error == nil { name = "" } }.disabled(name.isEmpty)
                }
                if let current = store.current {
                    HStack {
                        Label(current.folderName ?? "未关联本地资料", systemImage: "folder")
                        Spacer()
                        Button("选择项目文件夹…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true; panel.canChooseFiles = false
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let folder = panel.url {
                                store.setFolder(folder); files = []; checked = []; refresh = UUID()
                            }
                        }
                        if current.folder != nil {
                            Button("解除关联") { store.setFolder(nil); checked = []; files = [] }
                        }
                    }
                    Text("仅列出目录顶层 256 KB 以内的 UTF-8 文本与 Markdown，最多勾选 5 份参与本次检索。")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(files, id: \.self) { file in
                        Toggle(file, isOn: Binding(get: { checked.contains(file) }, set: {
                            if $0 { checked.insert(file) } else { checked.remove(file) }
                        })).disabled(!checked.contains(file) && checked.count >= 5)
                    }
                    Divider()
                    Text("项目会议").font(.headline)
                    ForEach(library.meetings, id: \.id) { meeting in
                        let owner = store.project(of: meeting.id)
                        HStack {
                            Text(meeting.title).lineLimit(1)
                            Text(meeting.startedAt.formatted(date: .numeric, time: .omitted)).foregroundStyle(.secondary)
                            Spacer()
                            if let other = store.projects.first(where: { $0.id == owner && $0.id != current.id }) {
                                Text(other.name).foregroundStyle(.secondary)
                            }
                            Button(owner == current.id ? "移出项目" : owner == nil ? "加入项目" : "移到此项目") {
                                store.assign(meeting.id, to: owner == current.id ? nil : current.id)
                                clear(); refresh = UUID()
                            }.disabled(meeting.endedAt == nil)
                        }
                    }
                    Divider()
                }
                CodexConnectionView()
            }.disabled(running != nil)
        }
    }
    private func load() async {
        let folder = store.current?.folder
        history = []
        var collected = [ProjectSource]()
        for meeting in meetings where meeting.endedAt != nil {
            if Task.isCancelled { return }
            do { collected += try await ProjectSearch.collect(meeting, store: store, speech: false) }
            catch { return }
            await Task.yield()
        }
        guard !Task.isCancelled else { return }
        history = collected
        if let folder {
            do {
                let names = try await Task.detached { try ProjectFolder.files(folder) }.value
                if !Task.isCancelled { files = names }
            } catch { if !Task.isCancelled { info = "目录授权已失效或无法打开，请重新选择。" } }
        }
    }
    private func clear() {
        preview = ""; results = []; answer = ""; info = ""; followUp = ""
    }
    private func prepare(brief: Bool) {
        guard running == nil else { return }
        clear()
        let folder = store.current?.folder, selected = checked
        let query = question
        running = Task {
            defer { running = nil }
            do {
                var corpus: [ProjectSource] = []
                let cutoff = Calendar.current.date(byAdding: .day, value: -60, to: Date()) ?? Date()
                for meeting in meetings where meeting.endedAt != nil {
                    try Task.checkCancellation()
                    if brief && !showAll && meeting.startedAt < cutoff { continue }
                    let rows = try await ProjectSearch.collect(meeting, store: store, speech: true)
                    if brief && !includeDone {
                        corpus += rows.filter { !$0.canComplete || !store.isDone($0) }
                    } else {
                        corpus += rows
                    }
                    await Task.yield()
                }
                let hits = try await ProjectSearch.retrieve(corpus, query: query, brief: brief,
                                                            folder: folder, selected: selected)
                try Task.checkCancellation()
                guard !hits.isEmpty else { info = "没有匹配材料，试试更短的关键词或检查项目分组。"; return }
                results = hits
                preview = try ProjectSearch.prompt(query, sources: hits, vocabulary: vocabulary)
            } catch is CancellationError { info = "已取消检索。" }
            catch { info = "所选文件不可用或编码有误，未发送任何内容。请检查资料授权。" }
        }
    }
    private func ask(following: Bool = false) {
        guard running == nil, !preview.isEmpty else { return }
        info = "正在通过本机 Codex 向 ChatGPT 提问…"
        running = Task {
            defer { running = nil }
            do {
                let prompt = following
                    ? preview + "\n上轮对话仅作上下文，以原材料为依据。\n" + String(answer.suffix(7000)) + "\n本次追问 " + followUp
                    : preview
                let response = try await CodexClient.run("ask", prompt: prompt)
                try Task.checkCancellation()
                answer = following ? answer + "\n\n追问  " + followUp + "\n" + response : response
                followUp = ""
                info = ProjectSearch.validCitations(in: response, count: results.count)
                    ? "AI 生成，请按下方编号核对原话。" : "回答缺少可核对的来源或有无效编号，请勿直接采纳。"
            } catch is CancellationError { info = "已取消。" }
            catch { info = error.localizedDescription }
        }
    }
    private func play(_ ref: ProjectSource) {
        guard let id = ref.meeting, let start = ref.start, let end = ref.end else { return }
        listening?.cancel()
        listening = Task {
            await player.prepare(meetingID: id)
            guard !Task.isCancelled, player.meetingID == id else { return }
            if !player.playExcerpt(start: start, end: end) { info = "原录音不可用，请打开会议检查。" }
        }
    }
}
