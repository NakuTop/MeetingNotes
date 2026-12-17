import Foundation

// A one-request service. It cannot receive executable names, paths, arguments,
// credentials, environment variables or file handles from the UI.
final class Bridge: NSObject, MNCodexProtocol, @unchecked Sendable {
    let lock = NSLock()
    var process: Process?
    var used = false
    var cancelled = false
    static let locations = [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "/Applications/Codex.app/Contents/Resources/codex",
        "/opt/homebrew/bin/codex", "/usr/local/bin/codex"
    ]

    func cancel() {
        lock.lock()
        cancelled = true
        if let process, process.isRunning { process.terminate() }
        lock.unlock()
    }

    func request(_ operation: String, prompt: String, modelID: String, effort: String,
                 reply: @escaping (String, String) -> Void) {
        lock.lock()
        guard !used, !cancelled else { lock.unlock(); reply("", "请求已结束。"); return }
        used = true
        lock.unlock()
        guard let arguments = CodexCommand.arguments(operation, modelID: modelID, effort: effort), prompt.utf8.count <= 700_000,
              (operation == "ask") == !prompt.isEmpty else { reply("", "请求无效或内容过长。"); return }
        guard let cli = Self.locations.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            reply("", "没有找到本机 Codex，请安装或更新 Codex。"); return
        }
        do {
            if operation == "ask" || operation == "models" {
                let status = try execute(cli, ["login", "status"], "", timeout: 10)
                guard status.0 == 0, status.1.localizedCaseInsensitiveContains("using ChatGPT") else {
                    reply("", "请先在 Codex 使用 ChatGPT 账号登录。"); return
                }
            }
            let result = try execute(cli, arguments, prompt, timeout: CodexCommand.timeout(operation, effort: effort))
            if operation == "status" {
                reply(result.0 == 0 && result.1.localizedCaseInsensitiveContains("using ChatGPT")
                      ? "本机 Codex 已连接 ChatGPT" : "未检测到 ChatGPT 登录，请连接账号。", "")
            } else if result.0 != 0 && lock.withLock({ cancelled }) {
                reply("", "Codex 请求超时，请降低推理强度或稍后重试。")
            } else if result.0 != 0 && !modelID.isEmpty {
                reply("", "Codex 未能使用所选模型完成生成。请刷新模型列表，并检查登录、额度和网络。")
            } else if result.0 != 0 {
                reply("", "Codex 未完成请求。请检查登录状态、版本、账号额度或网络。")
            } else if operation == "login" {
                reply("登录流程已完成，请检查连接。", "")
            } else if result.1.isEmpty {
                reply("", "Codex 没有返回文字。")
            } else {
                reply(result.1, "")
            }
        } catch {
            reply("", operation == "models" ? "无法获取模型列表，请检查 Codex 版本和网络后刷新。"
                                              : "无法在本机运行 Codex，请检查安装与网络。")
        }
    }

    private func execute(_ cli: String, _ args: [String], _ prompt: String, timeout: Double) throws -> (Int32, String) {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        p.currentDirectoryURL = directory
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            "HOME": fm.homeDirectoryForCurrentUser.path, "TMPDIR": directory.path,
            "LANG": "en_US.UTF-8", "USER": NSUserName(), "NO_COLOR": "1"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = args == ["login","status"] ? output : FileHandle.nullDevice
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try p.run()
            process = p
        }
        let timer = DispatchWorkItem { [weak self] in self?.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        defer { timer.cancel(); lock.withLock { process = nil } }
        if args.first == "app-server" {
            defer {
                try? input.fileHandleForWriting.close()
                if p.isRunning { p.terminate() }
                p.waitUntilExit()
            }
            return (0, try Self.modelList(input: input.fileHandleForWriting, output: output.fileHandleForReading))
        }
        DispatchQueue.global().async {
            try? input.fileHandleForWriting.write(contentsOf: Data(prompt.utf8))
            try? input.fileHandleForWriting.close()
        }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data.prefix(800_000), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // A metadata-only JSONL exchange. Never open a thread, run a turn or
    // forward unsolicited events, raw errors or account details to the app.
    private static func modelList(input: FileHandle, output: FileHandle) throws -> String {
        func send(_ payload: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: payload)
            data.append(10)
            try input.write(contentsOf: data)
        }
        var buffer = Data()
        func receive(_ id: Int) throws -> [String: Any] {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: end)
                    buffer.removeSubrange(...end)
                    if line.isEmpty { continue }
                    let event = try JSONSerialization.jsonObject(with: line) as? [String: Any]
                    guard event?["id"] as? Int == id, event?["method"] == nil else { continue }
                    guard let result = event?["result"] as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
                    return result
                }
                let data = output.availableData
                guard !data.isEmpty, buffer.count + data.count <= 4_194_304 else { throw CocoaError(.fileReadCorruptFile) }
                buffer.append(data)
            }
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        let info = ["name": "meeting_notes", "title": "MeetingNotes", "version": version]
        try send(["method": "initialize", "id": 1, "params": ["clientInfo": info, "capabilities": [:]]])
        _ = try receive(1)
        try send(["method": "initialized", "params": [:]])
        var params: [String: Any] = ["limit": 100, "includeHidden": false, "modelProvider": "openai"]
        var rows: [[String: Any]] = []
        for id in 2...6 {
            try send(["method": "model/list", "id": id, "params": params])
            let result = try receive(id)
            guard let page = result["data"] as? [[String: Any]], page.count <= 100 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            rows += page
            guard let cursor = result["nextCursor"] as? String, !cursor.isEmpty else {
                let models = CodexModelOption.visible(rows)
                guard !models.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                return String(decoding: try JSONEncoder().encode(models), as: UTF8.self)
            }
            params["cursor"] = cursor
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}

final class Delegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid(),
              let requirement = Bundle.main.object(forInfoDictionaryKey: "MeetingNotesClient") as? String
        else { return false }
        connection.setCodeSigningRequirement(requirement)
        let bridge = Bridge()
        connection.exportedInterface = NSXPCInterface(with: MNCodexProtocol.self)
        connection.exportedObject = bridge
        connection.invalidationHandler = { bridge.cancel() }
        connection.resume()
        return true
    }
}

let delegate = Delegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
