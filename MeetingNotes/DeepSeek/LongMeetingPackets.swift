import Foundation

enum DocumentRun {
    @TaskLocal static var progress: (@Sendable (String) async -> Void)?
    @TaskLocal static var issue: (@Sendable (String) async -> Void)?

    static func reason(_ error: Error, codex: Bool) -> String {
        if let failure = error as? CodexFailure { return failure.message }
        let service = codex ? "Codex" : "DeepSeek"
        if error is DecodingError { return "\(service) 的文档格式不完整。请重新生成或切换服务。" }
        switch error as? DeepSeekClientError {
        case .unauthorized: return "DeepSeek 密钥未通过验证，请在设置里检查 API Key。"
        case .rateLimited: return "DeepSeek 请求过于频繁，请稍后重试。"
        case .http(402): return "DeepSeek 账户余额不足，请检查账户或切换到 Codex。"
        case .timeout: return "\(service) 响应超时，请检查网络后重试。"
        case .transport: return "\(service) 网络连接失败，请检查网络。"
        case .inputTooLarge: return "\(service) 的材料超出分段上限，请检查超长笔记或书签。"
        case .truncated, .invalidSummaryJSON, .invalidDetailedMinutesJSON, .invalidResponse:
            return "\(service) 返回的内容被截断或格式不完整，可重试或切换服务。"
        case .contentFiltered: return "\(service) 未返回可用内容，请核对输入。"
        case let .http(code), let .server(code): return "\(service) 请求失败（HTTP \(code)）。请稍后重试。"
        default: return "\(service) 暂时无法生成文档，已有内容保留在本机。"
        }
    }
}

// A short ASR utterance can cost more in timestamps and JSON keys than in
// speech. Bound the encoded requests, keep stable source links locally.
struct LongMeetingPackets: Sendable {
    static let bytes = 140 * 1024
    let messages: [String]
    let originals: [String: String]

    private struct Envelope: Encodable {
        let mode: String
        let title: String
        let format = "每条转录为 [来源编号, 起始毫秒, 结束毫秒, 说话人, 原话]。citations 的 sourceID 填来源编号，如 S1。"
        let transcripts: [[String]]
        let userNotes: [MeetingUserNoteInput]
        let bookmarks: [MeetingBookmarkInput]
    }
    func restored(_ citations: [MeetingCitation]?) -> [MeetingCitation]? {
        citations?.compactMap { ref in
            guard let id = originals[ref.sourceID] else { return nil }
            return MeetingCitation(item: ref.item, sourceID: id)
        }
    }
    static func plan(_ input: MeetingSummaryInput, limit: Int = bytes) throws -> LongMeetingPackets {
        let encoder = JSONEncoder()
        func encode(_ rows: [[String]], partial: Bool) throws -> Data {
            try encoder.encode(Envelope(mode: partial ? "partial" : "final", title: input.title, transcripts: rows,
                                        userNotes: partial ? [] : MeetingUserNoteInputPolicy.ordered(input.userNotes),
                                        bookmarks: partial ? [] : input.bookmarks))
        }
        guard !input.transcripts.isEmpty else { throw DeepSeekClientError.inputTooLarge }
        let overhead = try encode([], partial: true).count
        guard overhead < limit else { throw DeepSeekClientError.inputTooLarge }
        var groups = [[[String]]]()
        var active: [[String]] = []
        var size = overhead
        var lookup = [String: String]()
        for (index, row) in input.transcripts.enumerated() {
            try Task.checkCancellation()
            let code = "S\(index + 1)"
            lookup[code] = row.sourceKey
            guard let start = Int(exactly: (row.startTime * 1000).rounded()),
                  let end = Int(exactly: (row.endTime * 1000).rounded()) else {
                throw DeepSeekClientError.invalidResponse
            }
            let prefix = [code, String(start), String(end), row.speakerLabel ?? "未标注"]
            var remaining = row.text[...]
            repeat {
                var part = remaining.prefix(12_000)
                var fields = prefix + [String(part)]
                var cost = try encoder.encode(fields).count
                while overhead + cost > limit {
                    guard part.count > 1 else { throw DeepSeekClientError.inputTooLarge }
                    part = part.prefix(part.count / 2)
                    fields = prefix + [String(part)]
                    cost = try encoder.encode(fields).count
                }
                if size + cost + (active.isEmpty ? 0 : 1) > limit {
                    groups.append(active); active = []; size = overhead
                }
                size += cost + (active.isEmpty ? 0 : 1)
                active.append(fields)
                remaining = remaining[part.endIndex...]
            } while !remaining.isEmpty
        }
        if !active.isEmpty { groups.append(active) }
        if groups.count == 1 {
            let data = try encode(groups[0], partial: false)
            if data.count <= limit {
                return .init(messages: [String(decoding: data, as: UTF8.self)], originals: lookup)
            }
            if groups[0].count > 1 {
                let mid = groups[0].count / 2
                groups = [Array(groups[0].prefix(mid)), Array(groups[0].dropFirst(mid))]
            } else { throw DeepSeekClientError.inputTooLarge }
        }
        let parts = try groups.map { group in
            let bytes = try encode(group, partial: true)
            guard bytes.count <= limit else { throw DeepSeekClientError.inputTooLarge }
            return String(decoding: bytes, as: UTF8.self)
        }
        return .init(messages: parts, originals: lookup)
    }
}
