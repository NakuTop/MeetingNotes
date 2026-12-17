import XCTest
@testable import MeetingNotes

private actor PacketHTTP: HTTPClient {
    struct Input: Decodable { let messages: [Message] }
    struct Message: Decodable { let content: String }
    private(set) var sent: [String] = []
    let minutes: Bool

    init(minutes: Bool) { self.minutes = minutes }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let requestBody = try JSONDecoder().decode(Input.self, from: XCTUnwrap(request.httpBody))
        sent.append(try XCTUnwrap(requestBody.messages.last?.content))
        let refs = [MeetingCitation(item: "确认", sourceID: "S1"), MeetingCitation(item: "无效", sourceID: "S999999")]
        let data: Data
        if minutes {
            data = try JSONEncoder().encode(GeneratedDetailedMinutes(overview: "测试纪要",
                sections: [.init(title: "方案", timeRange: nil, speakers: [], content: "讨论")],
                decisions: ["确认"], actionItems: [], openQuestions: [], citations: refs))
        } else {
            data = try JSONEncoder().encode(GeneratedMeetingSummary(suggestedTitle: "测试", overview: "测试总结",
                keyPoints: [], decisions: ["确认"], actionItems: [], bookmarkInsights: [], citations: refs))
        }
        let response = try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": "stop", "message": ["content": String(decoding: data, as: UTF8.self), "role": "assistant"]]]
        ])
        return (response, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor
final class LongMeetingWorkflowTests: XCTestCase {
    private struct Packet: Decodable {
        let mode: String
        let transcripts: [[String]]
    }
    private func synthetic() -> MeetingSummaryInput {
        var rows: [MeetingTranscriptInput] = []
        for n in 0..<5_782 {
            let start = Double(n) * 1.5551238991234
            rows.append(.init(startTime: start, endTime: start + 1.374982321,
                text: n % 3 == 0 ? "确定下周开会" : "核对项目清单。", speakerLabel: "说话人\(n % 9 + 1)"))
        }
        return .init(title: "虚构项目会", transcripts: rows, bookmarks: [.init(timestamp: 39, excerpt: "书签摘录")],
                     userNotes: [.init(timestamp: 52, text: "补充说明")])
    }

    func testThousandsOfShortRowsKeepOrderAndReferencesWhenMerged() async throws {
        let input = synthetic()
        let previous = try MeetingSummaryPrompt.userMessage(for: input).utf8.count
        XCTAssertGreaterThan(previous, 700_000)
        for minutes in [false,true] {
            let transport = PacketHTTP(minutes: minutes)
            let client = DeepSeekClient(apiKey: "fixture", httpClient: transport)
            let refs: [MeetingCitation]?
            if minutes {
                refs = try await client.detailedMinutes(input: input, model: "fixture").citations
            } else {
                refs = try await client.summarize(input: input, model: "fixture").citations
            }
            let sent = await transport.sent
            let limit = minutes ? DetailedMinutesInputLimits().requestByteLimit : LongMeetingPackets.bytes
            XCTAssertGreaterThan(sent.count, 2)
            let chunks = sent.dropLast()
            let packets = try chunks.map { try JSONDecoder().decode(Packet.self, from: Data($0.utf8)) }
            XCTAssertTrue(packets.allSatisfy { $0.mode == "partial" })
            XCTAssertTrue(chunks.allSatisfy { $0.utf8.count <= limit })
            let rows = packets.flatMap(\.transcripts)
            XCTAssertEqual(rows.count, input.transcripts.count)
            XCTAssertTrue(rows.enumerated().allSatisfy { i,row in
                row[0] == "S\(i+1)" && row[4] == input.transcripts[i].text && row[3] == input.transcripts[i].speakerLabel
            })
            let last = try XCTUnwrap(sent.last)
            XCTAssertTrue(last.contains("书签摘录") && last.contains("补充说明"))
            XCTAssertTrue(last.contains(minutes ? "partialMinutes" : "partialSummaries"))
            XCTAssertEqual(refs,[MeetingCitation(item: "确认", sourceID: input.transcripts[0].sourceKey)])
            print("SYNTHETIC_PACKETS",minutes ? "minutes" : "summary",previous,chunks.count,chunks.map { $0.utf8.count }.max() ?? 0)
        }
    }

    func testLongIndividualUtteranceIsSplitAtValidCharactersAndOversizedOrInvalidMetadataFails() throws {
        let text = String(repeating: "汉字💡\\\"", count: 3_200)
        let input = MeetingSummaryInput(title: "测", transcripts: [.init(startTime: 1, endTime: 3, text: text)], bookmarks: [])
        let plan = try LongMeetingPackets.plan(input,limit: 4000)
        let rows = try plan.messages.flatMap { try JSONDecoder().decode(Packet.self, from: Data($0.utf8)).transcripts }
        XCTAssertEqual(rows.map { $0[4] }.joined(),text)
        XCTAssertEqual(plan.originals.count, 1)
        XCTAssertThrowsError(try LongMeetingPackets.plan(input,limit: 20))
        XCTAssertThrowsError(try LongMeetingPackets.plan(.init(title: "", transcripts: [
            .init(startTime: .infinity,endTime: 3,text: "无效时间")
        ],bookmarks: [])))
    }

    func testSpeakerSamplesRespectSourceOverlapSilenceManualIdentityAndClipLimit() throws {
        func row(_ t: Double, _ duration: Double, _ speaker: String = "A", source: TranscriptAudioSource = .room,
                 status: SpeakerAttributionStatus = .attributed, echo: Bool = false) -> CanonicalTranscriptEntry {
            let id = UUID()
            return .init(id: id, transcriptIDs: [id], startTime: t, endTime: t+duration, text: "样本",
                         speakerID: speaker, source: source, isManuallyEdited: false, attributionStatus: status,
                         sourceEvidence: echo ? .possibleEcho : nil)
        }
        let rows = [row(0,2),row(2.1,2),row(4.2,2),row(8,3),row(11,3,"B"),row(14,3),
                    row(17,3,source:.microphone),row(20,6,echo:true),row(26,6,status:.overlapping),
                    row(32,6,status:.manuallyAssigned),row(39,35),row(75,9),row(77,7,"B"),row(86,8)]
        let a = try XCTUnwrap(VoiceGroup.make(rows, excluding: [rows.last!.id]).first)
        XCTAssertEqual(a.windows.count,3)
        XCTAssertEqual(a.automatic.count,2)
        XCTAssertTrue(a.windows.contains { $0.startTime == 0 && $0.transcriptIDs.count == 3 })
        XCTAssertTrue(a.windows.contains { $0.startTime == 39 && $0.endTime == 59 })
        XCTAssertFalse(a.automatic.contains { $0.attributionStatus == .manuallyAssigned })
        let durations: [Double] = [5, 12, 11, 13, 14, 15, 16, 6]
        let spread = try XCTUnwrap(VoiceGroup.make(durations.enumerated().map { i, duration in
            row(Double(i * 30), duration)
        }).first)
        XCTAssertEqual(spread.automatic.map(\.startTime), [30,60,90])
        XCTAssertTrue(spread.windows.contains { $0.startTime == 0 })
        XCTAssertTrue(spread.windows.contains { $0.startTime == 210 })
        XCTAssertEqual(Set(spread.windows.map(\.id)).count, spread.windows.count)
    }

    func testCachedQuoteIndexSupportsRelinkingWithoutReturningThePinnedRow() async {
        let a = MeetingTranscriptInput(startTime: 0, endTime: 2, text: "开会确认项目")
        let b = MeetingTranscriptInput(startTime: 3, endTime: 6, text: "项目进度")
        let index = await QuoteIndex.build([a,b,b])
        let results = await index.find("项目", excluding: a.sourceKey)
        XCTAssertEqual(results,[b])
        XCTAssertEqual(index.rows[a.sourceKey], a)
    }

    func testGenerationProblemsIdentifyTheChosenService() {
        XCTAssertTrue(DocumentRun.reason(DeepSeekClientError.timeout, codex: true).contains("Codex"))
        XCTAssertTrue(DocumentRun.reason(DeepSeekClientError.unauthorized, codex: false).contains("密钥"))
        XCTAssertTrue(DocumentRun.reason(DeepSeekClientError.http(402), codex: false).contains("余额"))
        XCTAssertEqual(DocumentRun.reason(CodexFailure(message:"需要登录 ChatGPT"),codex:true),"需要登录 ChatGPT")
    }
}
