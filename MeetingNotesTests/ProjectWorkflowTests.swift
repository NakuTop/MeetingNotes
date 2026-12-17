import Foundation
import XCTest
@testable import MeetingNotes

@MainActor
final class ProjectWorkflowTests: XCTestCase {
    private func store() -> MeetingProjects {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("projects.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        return MeetingProjects(url: url)
    }

    func testProjectMetadataVocabularyAndCompletionSurviveRestartAndDeletion() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let library = MeetingProjects(url: url)
        library.create("甲")
        let a = try XCTUnwrap(library.active)
        let meeting = UUID()
        library.assign(meeting, to: a)
        XCTAssertTrue(library.add(preferred: "PTCOG", heard: "PT狗", to: a))
        XCTAssertTrue(library.add(preferred: "PTCOG", heard: "PT狗", to: a))
        XCTAssertFalse(library.add(preferred: "PTCOG", heard: "PTCOG", to: a))
        library.create("乙")
        let other = try XCTUnwrap(library.active)
        XCTAssertTrue(library.terms(in: other).isEmpty)
        XCTAssertTrue(library.terms(in: nil).isEmpty)
        let ref = ProjectSource(kind: .task, title: "旧标题", text: "下周提交材料", meeting: meeting)
        library.toggle(ref)
        let after = MeetingProjects(url: url)
        XCTAssertEqual(after.project(of: meeting), a)
        XCTAssertEqual(after.terms(in: a).count, 1)
        XCTAssertTrue(after.isDone(.init(kind: .task, title: "新标题", text: ref.text, meeting: meeting)))
        XCTAssertFalse(after.isDone(.init(kind: .task, title: "旧标题", text: ref.text, meeting: UUID())))
        XCTAssertFalse(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains(ref.text))
        after.forget(meeting)
        XCTAssertFalse(after.isDone(ref))
        XCTAssertNil(after.project(of: meeting))
    }

    func testCorruptLibraryIsPreserved() throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let corrupt = Data("bad".utf8)
        try corrupt.write(to: url)
        let library = MeetingProjects(url: url)
        library.create("不可写")
        XCTAssertNotNil(library.error)
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    func testExactReferenceValidatedAndInvalidatedAfterCorrection() throws {
        let library = store()
        let meeting = MeetingRecord(title: "测试", mode: .offline, state: .ready, startedAt: .now, endedAt: .now)
        meeting.transcripts = [.init(startTime: 4, endTime: 7, text: "通过第二版。", isFinal: true),
                               .init(startTime: 9, endTime: 11, text: "未完成内容", isFinal: false)]
        meeting.summary = .init(overview: "摘要", keyPoints: [], decisions: ["采用第二版"],
                                actionItems: [ActionItem](), bookmarkInsights: [], model: "test")
        let rows = MeetingDocumentInputBuilder.inputs(for: meeting).transcripts
        XCTAssertEqual(rows.count,1)
        library.remember([.init(item: "无此项", sourceID: rows[0].sourceKey),
                          .init(item: "采用第二版", sourceID: "S999")], meeting: meeting.id, items: ["采用第二版"], inputs: rows)
        XCTAssertNil(library.link(meeting: meeting.id, text: "采用第二版"))
        library.remember([.init(item: "采用第二版", sourceID: rows[0].sourceKey)], meeting: meeting.id, items: ["采用第二版"], inputs: rows)
        let original = ProjectSearch.sources(meeting, store: library, speech: true)
        XCTAssertEqual(original.first(where: { $0.kind == .decision })?.start,4)
        meeting.transcripts.first?.text = "否决第二版"
        XCTAssertNil(ProjectSearch.sources(meeting, store: library, speech: true).first(where: { $0.kind == .decision })?.start)
        let input = MeetingSummaryInput(title: "会", transcripts: rows, bookmarks: [])
        XCTAssertTrue(try DetailedMinutesPrompt.userMessage(for: input).contains(rows[0].sourceKey))
        XCTAssertTrue(try MeetingSummaryPrompt.userMessage(for: input).contains(rows[0].sourceKey))
    }

    func testSearchSnapshotKeepsFirstSpeechAtEqualTimeAndPreservesCitations() async throws {
        let library = store()
        let meeting = MeetingRecord(title: "测试", mode: .offline, state: .ready, startedAt: .now, endedAt: .now)
        meeting.transcripts = [
            .init(startTime: 1, endTime: 2, text: "甲", isFinal: true),
            .init(startTime: 1, endTime: 3, text: "乙", isFinal: true),
            .init(startTime: 1, endTime: 4, text: "甲", isFinal: true),
            .init(startTime: 5, endTime: 6, text: "甲", isFinal: true)
        ]
        meeting.summary = .init(overview: "摘要", keyPoints: [], decisions: ["通过", "通过"],
                                actionItems: [ActionItem](), bookmarkInsights: [], model: "test")
        let input = ProjectSearch.snapshot(meeting, store: library, speech: false)
        XCTAssertTrue(input.rows.isEmpty)
        let quote = try XCTUnwrap(MeetingDocumentInputBuilder.speech(for: meeting).first)
        library.link(meeting: meeting.id, text: "通过", source: quote.sourceKey)
        let linked = try await ProjectSearch.collect(meeting, store: library, speech: false)
        XCTAssertEqual(linked.filter { $0.kind == .decision }.map(\.start), [1])
        let sources = try await ProjectSearch.collect(meeting, store: library, speech: true)
        XCTAssertEqual(sources.filter { $0.kind == .speech }.map(\.end), [2, 3, 6])
        XCTAssertEqual(sources, ProjectSearch.sources(meeting, store: library, speech: true))
        library.link(meeting: meeting.id, text: "通过", source: nil)
        let updated = try await ProjectSearch.collect(meeting, store: library, speech: false)
        XCTAssertNil(updated.first(where: { $0.kind == .decision })?.start)
    }

    func testRankingKeepsStableDiversityAndChineseAndLatinScores() {
        let a = UUID(), b = UUID()
        let rows = [
            ProjectSource(kind: .note, title: "项目", text: "无关", meeting: a),
            ProjectSource(kind: .speech, title: "项目", text: "项目验收 abc", meeting: a, speaker: "甲"),
            ProjectSource(kind: .decision, title: "项目", text: "项目验收 ABC", meeting: a),
            ProjectSource(kind: .speech, title: "项目", text: "项目验收 abc", meeting: a, speaker: "乙"),
            ProjectSource(kind: .overview, title: "项目", text: "今天验收", meeting: b)
        ]
        let exact = ProjectSearch.ranked(rows, query: "  项目验收 ABC  ")
        XCTAssertEqual(exact, [rows[2], rows[1], rows[3], rows[4], rows[0]])
        XCTAssertEqual(ProjectSearch.ranked(rows, query: "", limit: 4), [rows[2], rows[4], rows[0], rows[1]])
        XCTAssertEqual(ProjectSearch.ranked(rows, query: "ABC", limit: 2), [rows[2], rows[1]])
        XCTAssertEqual(ProjectSearch.ranked(rows, query: "甲"), [rows[1]])
    }

    func testChineseRetrievalDiversityAndCitationRange() throws {
        let a = UUID(), b = UUID()
        let rows = (0..<7).map { ProjectSource(kind: .speech, title: "例会", text: "验收要求第\($0)项", meeting: a) } +
            [ProjectSource(kind: .speech, title: "复盘", text: "验收已完成", meeting: b),
             ProjectSource(kind: .speech, title: "其他", text: "不相关内容")]
        let hits = ProjectSearch.ranked(rows, query: "验收", limit: 4)
        XCTAssertEqual(hits.count, 4)
        XCTAssertTrue(hits.contains(where: { $0.meeting == b }))
        let text = try ProjectSearch.prompt("验收", sources: hits, vocabulary: [])
        XCTAssertFalse(text.contains("不相关内容"))
        XCTAssertTrue(ProjectSearch.validCitations(in: "甲 [M1] 乙 [M4]", count: 4))
        XCTAssertFalse(ProjectSearch.validCitations(in: "甲 [M1] 乙 [M5]", count: 4))
        XCTAssertFalse(ProjectSearch.validCitations(in: "无编号", count: 4))
    }

    func testDocumentSlicesPreserveUnicodeContent() {
        let text = String(repeating: "甲👩🏽‍🔬", count: 450)
        let slices = ProjectFolder.split(text, name: "甲.md")
        XCTAssertEqual(slices.count,2)
        XCTAssertEqual(slices.map(\.text).joined(),text)
    }

    func testRetryIgnoresSilenceDCAndShortClips() {
        XCTAssertFalse(ASRRetry.voiced(.init(repeating: 0, count: 20000)))
        XCTAssertFalse(ASRRetry.voiced(.init(repeating: 0.4, count: 20000)))
        XCTAssertFalse(ASRRetry.voiced((0..<8000).map { sin(Float($0)) }))
        XCTAssertTrue(ASRRetry.voiced((0..<16000).map { sin(Float($0)) * 0.03 }))
        XCTAssertTrue(ASRRetry.suspect(String(repeating:"谢谢观看。",count:6)))
        XCTAssertFalse(ASRRetry.suspect("本周将按照最新方案组织部门验收并撰写报告。"))
    }

    func testBailianRegionPCMAndTaskContract() throws {
        for value in ["x.invalid", "ok@evil.com", "/ab", "-abc", "ab-"] {
            XCTAssertNil(BailianASR.endpoint(workspace: value, region: "cn-beijing"))
        }
        XCTAssertNil(BailianASR.endpoint(workspace: "ws-ok", region: "other"))
        let url = try XCTUnwrap(BailianASR.endpoint(workspace: "ws-ok", region: "cn-beijing"))
        let asr = BailianASR(url: url, key: "test-only", terms: ["PTCOG"])
        let run = try asr.command(id: "abc", start: true)
        XCTAssertTrue(run.contains("fun-asr-realtime") && run.contains("PTCOG"))
        XCTAssertFalse(run.contains("test-only"))
        XCTAssertFalse(try asr.command(id: "abc", start: false).contains("PTCOG"))
        XCTAssertEqual(BailianASR.pcm([0, 1, -1, Float.nan]),Data([0,0,255,127,1,128,0,0]))
    }

    func testOnlyFinalNonHeartbeatEventsUseAbsoluteTimeline() throws {
        let raw = #"{"header":{"event":"result-generated","task_id":"id"},"payload":{"output":{"sentence":{"sentence_end":true,"begin_time":250,"end_time":2450,"text":"内容","heartbeat":false}}}}"#
        func draft(_ s: String) throws -> TranscriptDraft? {
            try JSONDecoder().decode(BailianASR.Event.self, from: Data(s.utf8)).draft(offset: 30,duration: 2)
        }
        XCTAssertEqual(try draft(raw)?.startTime,30.25)
        XCTAssertEqual(try draft(raw)?.endTime,32)
        XCTAssertNil(try draft(raw.replacingOccurrences(of: "false",with: "true")))
        XCTAssertNil(try draft(raw.replacingOccurrences(of: "true",with: "false")))
    }
}

extension ProjectWorkflowTests {
    func testOriginalSpeechMatchesMeetingTimeAndFirstOccurrence() throws {
        let a = UUID(), b = UUID()
        let action = ProjectSource(kind: .task, title: "会", text: "督办", meeting: a, start: 11)
        let decision = ProjectSource(kind: .decision, title: "会", text: "决定", meeting: b, start: 11)
        let original = ProjectSource(kind: .speech, title: "会", text: "原话", meeting: a, start: 11)
        let other = ProjectSource(kind: .speech, title: "会", text: "其他", meeting: b, start: 11)
        let extra = ProjectSource(kind: .speech, title: "会", text: "另一个", meeting: a, start: 11)
        let result = try ProjectSearch.withOriginalSpeech([action, decision, action],
            in: [other,original,extra], limit: 24)
        XCTAssertEqual(result, [action,decision,original,other])
        XCTAssertEqual(ProjectSearch.ranked([action],query:"督办",limit:0),[])
    }

    func testCancelledSearchDoesNotDeliverHits() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProjectSearch.retrieve([], query: "费用", brief: false, folder: nil, selected: [])
        }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
    }
}
