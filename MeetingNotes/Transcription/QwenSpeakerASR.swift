import Foundation

/// An ephemeral label scoped to one HTTP request. Never a person's identity.
struct CloudSpeaker: Hashable, Sendable {
    let request: UUID
    let number: Int
}

extension BailianASR {
    static func wav(_ samples: [Float]) -> Data {
        var buffer = Data(capacity: 44 + 2 * samples.count)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { buffer.append(contentsOf: $0) }
        }
        let bytes = UInt32(samples.count * 2)
        buffer.append(contentsOf: "RIFF".utf8)
        append(bytes + 36)
        buffer.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(16000)); append(UInt32(32000)); append(UInt16(2)); append(UInt16(16))
        buffer.append(contentsOf: "data".utf8)
        append(bytes)
        buffer.append(pcm(samples[...]))
        return buffer
    }

    func qwenRequest(_ samples: [Float]) throws -> URLRequest {
        guard !samples.isEmpty, samples.count <= 16_000 * 120, let host = url.host,
              let endpoint = URL(string: "https://\(host)/api/v1/services/aigc/multimodal-generation/generation") else {
            throw Failure.invalidEvent
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 65)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var content: [[String: Any]] = []
        if !terms.isEmpty {
            content.append(["type": "input_text", "text": String(terms.joined(separator: "、").prefix(400))])
        }
        content.append(["type": "input_audio",
                        "input_audio": ["data": "data:audio/wav;base64," + Self.wav(samples).base64EncodedString()]])
        let payload: [String: Any] = [
            "model": "qwen-audio-3.1-asr-flash",
            "input": ["messages": [["role": "user", "content": content]]],
            "parameters": ["format": "wav", "sample_rate": "16000", "speaker_diarization_enabled": true]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    func qwen(_ samples: [Float], offset: Double) async throws -> [TranscriptDraft] {
        let session = URLSession(configuration: .ephemeral, delegate: ASRDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: qwenRequest(samples))
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.failed }
        return try QwenResult.decode(data, offset: offset, duration: Double(samples.count) / 16000)
    }
}

struct QwenResult: Decodable {
    struct Sentence: Decodable {
        struct Word: Decodable {
            let begin_time, end_time: Double?
            let text: String?
            let speaker_id: Int?
        }
        let text: String?
        let begin_time, end_time: Double?
        let sentence_end: Bool?
        let speaker_id: Int?
        let words: [Word]?
    }
    struct Output: Decodable {
        let sentences: [Sentence]?
        let sentence: Sentence?
    }
    let output: Output

    static func decode(_ data: Data, offset: Double, duration: Double) throws -> [TranscriptDraft] {
        let output = try JSONDecoder().decode(Self.self, from: data).output
        let request = UUID()
        func token(_ number: Int?) -> CloudSpeaker? {
            guard let number, number >= 0 else { return nil }
            return CloudSpeaker(request: request, number: number)
        }
        var result = [TranscriptDraft]()
        for s in output.sentences ?? output.sentence.map({ [$0] }) ?? [] {
            guard let text = TranscriptTextSanitizer.nonEmpty(s.text ?? "") else { continue }
            guard s.sentence_end != false, let a = s.begin_time, let b = s.end_time,
                  a >= 0, b > a, a < duration * 1000 else { throw BailianASR.Failure.invalidEvent }
            let start = offset + a / 1000, end = offset + min(b / 1000, duration)
            var words = [TranscriptWordTiming](), ids = [CloudSpeaker?]()
            for word in s.words ?? [] {
                guard let t = word.text, !t.isEmpty, let l = word.begin_time, let r = word.end_time,
                      l >= a, r > l, offset + l / 1000 < end else { continue }
                words.append(.init(text: t, startTime: offset + l / 1000, endTime: min(end, offset + r / 1000)))
                ids.append(token(word.speaker_id) ?? token(s.speaker_id))
            }
            let draft = TranscriptDraft(startTime: start, endTime: end, text: text,
                words: TranscriptWordAlignment.retainingWords(words, for: text, startTime: start, endTime: end),
                cloudSpeaker: token(s.speaker_id))
            guard let units = TranscriptWordAlignment.units(in: draft), units.count == ids.count, !units.isEmpty else {
                result.append(draft); continue
            }
            var i = 0
            while i < units.count {
                var j = i + 1
                while j < units.count && ids[j] == ids[i] { j += 1 }
                let range = units[i].range.lowerBound..<units[j-1].range.upperBound
                result.append(.init(startTime: i == 0 ? start : words[i].startTime,
                    endTime: j == units.count ? end : words[j-1].endTime, text: String(text[range]),
                    words: Array(words[i..<j]), cloudSpeaker: ids[i]))
                i = j
            }
        }
        return result
    }
}
