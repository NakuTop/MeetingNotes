import Foundation

// Only the two fixed Model Studio regions are allowed. Never interpret a
// workspace value as a URL or follow redirects carrying an Authorization header.
final class ASRDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct BailianASR: Sendable {
    let url: URL
    let key: String
    let terms: [String]
    var enhanced = false
    enum Failure: Error { case invalidEvent, failed, timeout }

    static func endpoint(workspace: String, region: String) -> URL? {
        guard ["cn-beijing", "ap-southeast-1"].contains(region),
              workspace.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/) != nil else { return nil }
        return URL(string: "wss://\(workspace).\(region).maas.aliyuncs.com/api-ws/v1/inference")
    }

    func command(id: String, start: Bool) throws -> String {
        let header = ["action": start ? "run-task" : "finish-task", "task_id": id, "streaming": "duplex"]
        var payload: [String: Any] = ["input": [String: String]()]
        if start {
            payload["task_group"] = "audio"
            payload["task"] = "asr"
            payload["function"] = "recognition"
            payload["model"] = "fun-asr-realtime"
            payload["parameters"] = ["format": "pcm", "sample_rate": 16000] as [String: Any]
            if !terms.isEmpty {
                let content = ["type": "input_text", "text": String(terms.joined(separator: "、").prefix(400))]
                let message: [String: Any] = ["role": "user", "content": [content]]
                payload["input"] = ["context": [message]]
            }
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: ["header": header, "payload": payload]), as: UTF8.self)
    }

    static func pcm(_ samples: ArraySlice<Float>) -> Data {
        let shorts = samples.map { v in Int16((min(1, max(-1, v.isFinite ? v : 0)) * 32767).rounded()).littleEndian }
        return shorts.withUnsafeBytes { Data($0) }
    }

    struct Event: Decodable {
        struct Header: Decodable { let event: String; let task_id: String }
        struct Payload: Decodable {
            struct Output: Decodable {
                struct Sentence: Decodable {
                    struct Word: Decodable { let text: String?; let punctuation: String?; let begin_time: Double?; let end_time: Double? }
                    let begin_time: Double?
                    let end_time: Double?
                    let sentence_end: Bool?
                    let heartbeat: Bool?
                    let text: String?
                    let words: [Word]?
                }
                let sentence: Sentence?
            }
            let output: Output?
        }
        let header: Header
        let payload: Payload?
        func draft(offset: Double, duration: Double) -> TranscriptDraft? {
            guard header.event == "result-generated", let s = payload?.output?.sentence,
                  s.sentence_end == true, s.heartbeat != true, let begin = s.begin_time, let end = s.end_time,
                  let text = TranscriptTextSanitizer.nonEmpty(s.text ?? "") else { return nil }
            let a = offset + max(0, begin / 1000), b = offset + min(duration, end / 1000)
            guard b > a else { return nil }
            let words = (s.words ?? []).compactMap { w -> TranscriptWordTiming? in
                guard let text = w.text, let x = w.begin_time, let y = w.end_time else { return nil }
                return .init(text: text + (w.punctuation ?? ""), startTime: offset + x / 1000, endTime: offset + y / 1000)
            }
            return .init(startTime: a, endTime: b, text: text,
                         words: TranscriptWordAlignment.retainingWords(words, for: text, startTime: a, endTime: b))
        }
    }

    func transcribe(_ samples: [Float], at offset: Double) async throws -> [TranscriptDraft] {
        if enhanced { return try await qwen(samples, offset: offset) }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let duration = Double(samples.count) / 16_000
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral, delegate: ASRDelegate(), delegateQueue: nil)
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil); session.invalidateAndCancel() }
        let timer = Task {
            try await Task.sleep(for: .seconds(duration + 40))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await socket.send(.string(command(id: id, start: true)))
            let first = try await receive(socket, id: id)
            guard first.header.event == "task-started" else { throw Failure.failed }
            for i in stride(from: 0, to: samples.count, by: 1600) {
                try Task.checkCancellation()
                try await socket.send(.data(Self.pcm(samples[i..<min(i + 1600, samples.count)])))
                if i + 1600 < samples.count { try await Task.sleep(for: .milliseconds(100)) }
            }
            try await socket.send(.string(command(id: id, start: false)))
            var output: [TranscriptDraft] = []
            while true {
                let event = try await receive(socket, id: id)
                switch event.header.event {
                case "task-finished": return TranscriptMerger().merge(output)
                case "result-generated":
                    if let row = event.draft(offset: offset, duration: duration), row != output.last { output.append(row) }
                default: throw Failure.failed
                }
            }
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
    }

    private func receive(_ socket: URLSessionWebSocketTask, id: String) async throws -> Event {
        let bytes: Data
        switch try await socket.receive() {
        case .string(let s): bytes = Data(s.utf8)
        case .data(let data): bytes = data
        @unknown default: throw Failure.invalidEvent
        }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        guard event.header.task_id == id else { throw Failure.invalidEvent }
        return event
    }
}
