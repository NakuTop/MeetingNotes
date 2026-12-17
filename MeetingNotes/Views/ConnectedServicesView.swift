import SwiftUI

struct CodexConnectionView: View {
    @AppStorage("documents.afterRecording") private var afterRecording = false
    @State private var task: Task<Void, Never>?
    @State private var status = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Codex 与 ChatGPT", systemImage: "bubble.left.and.text.bubble.right").font(.headline)
                Spacer()
                if task != nil { ProgressView().controlSize(.small); Button("取消") { task?.cancel() } }
                Button("检查连接") { run("status") }.disabled(task != nil)
                Button("登录 ChatGPT") { run("login") }.disabled(task != nil)
            }
            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            DocumentProviderPicker()
            Toggle("录音完成后自动生成重点总结", isOn: $afterRecording)
            Text("生成总结或纪要会把本场转录、书签、笔记和术语发送给所选服务。Codex 沿用 ChatGPT 登录。自动总结只处理之后正常结束的新录音，不会自动同步到 Notion。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.onDisappear { task?.cancel() }
    }
    private func run(_ operation: String) {
        status = operation == "login" ? "请在浏览器中完成登录…" : "正在检查本机登录…"
        task = Task {
            defer { task = nil }
            do {
                status = try await CodexClient.run(operation)
                try Task.checkCancellation()
                await CodexModelDirectory.shared.refresh(force: true)
            }
            catch is CancellationError { status = "已取消。" }
            catch { status = error.localizedDescription }
        }
    }
}

struct CloudTranscriptionSettings: View {
    @AppStorage("asr.workspace") private var workspace = ""
    @AppStorage("asr.region") private var region = "cn-beijing"
    @AppStorage("asr.retryLanguage") private var language = "zh"
    @State private var secret = ""
    @State private var message = ""
    let credentials: any CredentialStore
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("语音转写", systemImage: "waveform").font(.headline)
            Picker("本地异常片段重试语言", selection: $language) {
                Text("中文").tag("zh"); Text("英语").tag("en")
            }
            Text("本地自动识别中英文。检测到有声无字或明显重复时额外重试一次。").font(.callout).foregroundStyle(.secondary)
            Divider()
            Text("阿里云在线转录").font(.headline)
            Text("录音时可选 Fun-ASR 快速转写或千问 3.1 增强分人。普通录音和导入始终使用本机。")
                .font(.callout).foregroundStyle(.secondary)
            Group {
                Picker("工作空间地域", selection: $region) {
                    Text("北京").tag("cn-beijing"); Text("新加坡").tag("ap-southeast-1")
                }
                TextField("Workspace ID，如 ws-…", text: $workspace)
                SecureField("百炼 API Key，留空沿用钥匙串", text: $secret)
                HStack {
                    Button("保存密钥") { save() }.disabled(secret.isEmpty)
                    Button("移除密钥", role: .destructive) {
                        do { try credentials.delete(.bailian); secret = ""; message = "已删除百炼密钥。" }
                        catch { message = "无法移除密钥。" }
                    }
                }
            }
            if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary) }
        }.textFieldStyle(.roundedBorder)
    }

    private func save() {
        workspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard BailianASR.endpoint(workspace: workspace, region: region) != nil else {
            message = "请输入工作空间 ID，无需完整网址。"; return
        }
        let key = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains(where: \.isWhitespace) else { message = "请检查密钥格式。"; return }
        do { try credentials.save(key, for: .bailian); secret = ""; message = "密钥已保存到本机钥匙串。" }
        catch { message = "密钥未保存，请检查钥匙串权限。" }
    }
}

struct DocumentProviderPicker: View {
    @AppStorage("projects.codexDocuments") private var useCodex = false
    @AppStorage(CodexSelection.preferenceKey) private var stored = CodexClient.model
    private let directory = CodexModelDirectory.shared

    private var choice: CodexSelection { CodexSelection(generationModel: stored) ?? .automatic }
    private var current: CodexModelOption? { directory.models.first { $0.id == choice.modelID } }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { controls }
            VStack(alignment: .leading, spacing: 6) { controls }
        }
        .task(id: useCodex) {
            if useCodex { await directory.refresh() }
        }
    }

    @ViewBuilder
    private var controls: some View {
        Picker("默认生成服务", selection: $useCodex) {
            Text("Codex").tag(true)
            Text("DeepSeek").tag(false)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
        .help("重点总结、完整纪要和录音后的自动总结共用此设置")
        if useCodex { modelMenu }
    }

    private var modelMenu: some View {
        let problem = directory.failure ?? (directory.loading ? nil : choice.problem(in: directory.models))
        let name = current?.displayName ?? (choice.modelID.isEmpty ? "模型 · 自动" : choice.modelID)
        let effort = CodexCommand.effortLabels[choice.effort].map { " · " + $0 } ?? ""
        return Menu {
            if directory.loading { Text("正在获取模型…") }
            if let problem { Text(problem) }
            Picker("总结模型", selection: Binding(
                get: { choice.modelID },
                set: { stored = CodexSelection(modelID: $0).generationModel }
            )) {
                Text("自动").tag("")
                if current == nil && !choice.modelID.isEmpty {
                    Text(choice.modelID).tag(choice.modelID).disabled(true)
                }
                ForEach(directory.models) { option in
                    Text(option.displayName + (option.isDefault ? "（默认）" : "")).tag(option.id)
                }
            }.pickerStyle(.inline)
            if let current, !current.supportedEfforts.isEmpty {
                Divider()
                Picker("推理强度", selection: Binding(
                    get: { choice.effort },
                    set: { stored = CodexSelection(modelID: current.id, effort: $0).generationModel }
                )) {
                    let level = current.defaultEffort.flatMap { CodexCommand.effortLabels[$0] }
                    Text(level.map { "模型默认（" + $0 + "）" } ?? "模型默认").tag("")
                    ForEach(current.supportedEfforts, id: \.self) { key in
                        Text(CodexCommand.effortLabels[key] ?? key).tag(key)
                    }
                }.pickerStyle(.menu)
            }
            Divider()
            Button("刷新模型列表") { Task { await directory.refresh(force: true) } }
                .disabled(directory.loading)
        } label: {
            HStack(spacing: 4) {
                if problem != nil { Image(systemName: "exclamationmark.triangle") }
                Text(name + effort).lineLimit(1).truncationMode(.middle)
            }
        }
        .frame(minWidth: 94, idealWidth: 172, maxWidth: 208)
        .accessibilityLabel("Codex 总结模型")
        .accessibilityValue(name + effort)
        .help(problem ?? "选择总结模型和推理强度，自动保存并用于下次生成")
    }
}
