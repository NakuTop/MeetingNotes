import Foundation
import Observation

struct CodexFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

// A single stored value keeps the model and effort together, including
// when a running document spans multiple requests or the user switches providers.
struct CodexSelection: Equatable, Sendable {
    static let preferenceKey = "documents.codexSelection"
    static let automatic = CodexSelection(modelID: "")
    let modelID: String
    let effort: String

    init(modelID: String, effort: String = "") {
        self.modelID = modelID
        self.effort = effort
    }

    init?(generationModel: String) {
        if generationModel == CodexClient.model { self = .automatic; return }
        let parts = generationModel.components(separatedBy: " · ")
        guard (2...3).contains(parts.count), parts[0] == "Codex", CodexCommand.validID(parts[1]),
              parts.count == 2 || CodexCommand.effortLabels[parts[2]] != nil else { return nil }
        self.init(modelID: parts[1], effort: parts.count == 3 ? parts[2] : "")
    }

    var generationModel: String {
        if modelID.isEmpty { return CodexClient.model }
        return "Codex · " + modelID + (effort.isEmpty ? "" : " · " + effort)
    }

    var label: String {
        if modelID.isEmpty { return "自动" }
        return modelID + (CodexCommand.effortLabels[effort].map { " · " + $0 } ?? "")
    }

    func problem(in models: [CodexModelOption]) -> String? {
        guard !modelID.isEmpty else { return nil }
        guard let match = models.first(where: { $0.id == modelID }) else {
            return "当前账号没有列出 \(modelID)，请刷新或选择其他模型。"
        }
        if !effort.isEmpty && !match.supportedEfforts.contains(effort) {
            return "\(modelID) 不支持所选推理强度，请改用模型默认值。"
        }
        return nil
    }
}

@MainActor @Observable
final class CodexModelDirectory {
    static let shared = CodexModelDirectory()
    private(set) var models: [CodexModelOption] = []
    private(set) var failure: String?
    private(set) var loading = false
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var expires = Date.distantPast
    @ObservationIgnored private let fetch: @Sendable () async throws -> [CodexModelOption]

    init(fetch: @escaping @Sendable () async throws -> [CodexModelOption] = {
        let result = try await CodexClient.run("models")
        return try JSONDecoder().decode([CodexModelOption].self, from: Data(result.utf8))
    }) { self.fetch = fetch }

    func refresh(force: Bool = false) async {
        if let inFlight { await inFlight.value; return }
        guard force || Date() >= expires else { return }
        loading = true
        let task = Task { @MainActor in
            defer { loading = false; inFlight = nil }
            do {
                let options = try await fetch()
                guard !options.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                models = options
                failure = nil
                expires = Date().addingTimeInterval(600)
            } catch {
                models = []
                failure = (error as? CodexFailure)?.message ?? "没有可用的模型列表，请检查 Codex 并刷新。"
                expires = Date().addingTimeInterval(10)
            }
        }
        inFlight = task
        await task.value
    }

    func validate(_ choice: CodexSelection) async throws {
        guard choice != .automatic else { return }
        await refresh()
        try Task.checkCancellation()
        if let message = failure ?? choice.problem(in: models) { throw CodexFailure(message: message) }
    }
}

final class CodexClient: @unchecked Sendable {
    static let model = "Codex · ChatGPT"
    private let lock = NSLock()
    private var pending: CheckedContinuation<String, Error>?
    private var connection: NSXPCConnection?
    private var cancelled = false

    static func document(_ prompt: String, selection: CodexSelection) async throws -> String {
        try await CodexModelDirectory.shared.validate(selection)
        return try await run("ask", prompt: prompt, selection: selection)
    }

    static func run(_ operation: String, prompt: String = "", selection: CodexSelection? = nil) async throws -> String {
        let client = CodexClient()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                client.send(operation, prompt: prompt, selection: selection, continuation: continuation)
            }
        } onCancel: { client.finish(.failure(CancellationError())) }
    }

    private func send(_ operation: String, prompt: String, selection: CodexSelection?,
                      continuation: CheckedContinuation<String, Error>) {
        let app = Bundle.main.bundleIdentifier ?? "com.shenminghao.MeetingNotes"
        let service = NSXPCConnection(serviceName: app + ".CodexBridge")
        service.remoteObjectInterface = NSXPCInterface(with: MNCodexProtocol.self)
        let failure = CodexFailure(message: "本机 Codex 服务不可用，请检查应用签名和安装。")
        service.interruptionHandler = { [weak self] in self?.finish(.failure(failure)) }
        service.invalidationHandler = { [weak self] in self?.finish(.failure(failure)) }
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        pending = continuation
        connection = service
        service.resume()
        lock.unlock()
        guard let proxy = service.remoteObjectProxyWithErrorHandler({ _ in self.finish(.failure(failure)) })
                as? MNCodexProtocol else { finish(.failure(failure)); return }
        // Project Q&A retains its previous low-latency setting.
        let effort = selection?.effort ?? (operation == "ask" ? "low" : "")
        proxy.request(operation, prompt: prompt, modelID: selection?.modelID ?? "", effort: effort) { value, error in
            self.finish(error.isEmpty ? .success(value) : .failure(CodexFailure(message: error)))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + CodexCommand.timeout(operation, effort: effort) + 15) { [weak self] in
            self?.finish(.failure(CodexFailure(message: "Codex 请求超时，请稍后重试。")))
        }
    }

    private func finish(_ value: Result<String, Error>) {
        lock.lock()
        cancelled = true
        let continuation = pending, service = connection
        pending = nil
        connection = nil
        lock.unlock()
        service?.invalidate()
        continuation?.resume(with: value)
    }
}
