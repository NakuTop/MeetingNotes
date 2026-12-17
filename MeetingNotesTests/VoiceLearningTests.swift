import XCTest
@testable import MeetingNotes

private struct LessonExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) throws -> VoiceprintEmbedding {
        let x: Float = samples[0] > 0.08 ? 0.77 : 1
        let y: Float = samples[0] > 0.08 ? 0.75 : 1
        return .init(values: [x,sqrt(1-x*x)] + Array(repeating: 0,count: 254),speechSeconds: 7.5,
                     verification: [y,sqrt(1-y*y)] + Array(repeating: 0,count: 190))
    }
}

// All four candidates independently match the same reference, but the second
// differs from the others. The primary and verifier can disagree in this test.
private struct SupplementExtractor: VoiceprintExtracting {
    let both: Bool
    func extractVoiceprint(samples: [Float]) throws -> VoiceprintEmbedding {
        let x: Float = samples[0] < 0.08 ? 1 : 0.70 + samples[0] * 0.5
        let y = sqrt(1 - x * x)
        let side: Float = samples[0] == 0.12 ? -y : y
        return .init(values: [x, side] + Array(repeating: 0, count: 254), speechSeconds: 7.5,
                     verification: [x, both ? side : y] + Array(repeating: 0, count: 190))
    }
}

@MainActor
final class VoiceLearningTests: XCTestCase {
    private var original: [Float] { .init(repeating: 0.05,count: 128_000) }
    private var example: [Float] { .init(repeating: 0.10,count: 128_000) }
    private func source(_ id: UUID,_ start: Double = 0) -> VoiceSampleSource {
        .init(meetingID: id,track: .master,start: start,end: start+8)
    }
    private func meeting(_ repo: MeetingRepository) throws -> UUID {
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        try repo.appendTranscript(meetingID: id,start: 0,end: 8,text: "清晰发言",speakerID: "room-1")
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id,endedAt: .now,activeDuration: 8)
        return id
    }
    private func settings() -> AppSettingsStore {
        let result = AppSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        result.localVoiceprintsEnabled = true
        return result
    }

    private func supplement(both: Bool = true, count: Int = 4) async throws
        -> (VoiceLearningModel, VoiceprintTestStore, MeetingRepository, UUID, AppSettingsStore) {
        let repo = try MeetingRepository.inMemory()
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        var chunks = [MeetingAudioSampleChunk]()
        let signals: [Float] = [0.10, 0.12, 0.14, 0.16]
        for index in 0..<count {
            let start = Double(index * 12)
            try repo.appendTranscript(meetingID: id, start: start, end: start+8, text: "发言", speakerID: "room-1")
            chunks.append(.init(samples: .init(repeating: signals[index], count: 128_000), startingAt: start))
        }
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 48)
        try repo.setSpeakerDisplayName(meetingID: id, speakerID: "room-1", displayName: "甲")
        let bank = VoiceprintTestStore(), preferences = settings()
        let library = LocalVoiceprintLibrary(store: bank, extractor: SupplementExtractor(both: both), enabled: true)
        try await library.enroll(name: "甲", samples: original, consent: true, source: source(UUID()))
        let model = VoiceLearningModel(repository: repo, library: library,
            reader: .init(reader: VoiceprintTestReader(chunks)), settings: preferences, preferred: id)
        model.prepare()
        await model.job?.value
        return (model, bank, repo, id, preferences)
    }

    func testOnlyIsolatedClipNeedsReviewAndReplacementPreservesBothAnchors() async throws {
        let (model, bank, repo, id, preferences) = try await supplement()
        let check = try XCTUnwrap(model.check)
        XCTAssertEqual(check.disputed.question.source.startMS, 12000)
        XCTAssertEqual(check.replacement?.question.source.startMS, 36000)
        XCTAssertNil(check.disputed.verified)
        XCTAssertFalse(model.canSubmitBatch)
        model.consent = true
        model.addAutomatic()
        model.saveComparison()
        XCTAssertNil(model.job)
        model.skipComparison()
        XCTAssertTrue(preferences.hasRejectedVoice(check.disputed.question.key))
        XCTAssertTrue(check.retained.allSatisfy { !preferences.hasRejectedVoice($0.question.key) })
        XCTAssertEqual(bank.load()[0].vectors.count, 1)
        let selected = try XCTUnwrap(model.automatic.first)
        let options = model.alternates(for: selected)
        XCTAssertEqual(([selected] + options).map { $0.question.source.startMS }.sorted(), [0, 24000, 36000])
        let next = try XCTUnwrap(options.first)
        model.replace(selected, with: next)
        XCTAssertEqual(model.automatic.first?.id, next.id)
        model.consent = true
        model.addAutomatic()
        await model.job?.value
        XCTAssertEqual(bank.load()[0].vectors.count, 2)
        XCTAssertEqual(bank.load()[0].records?.last?.source, next.question.source)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID: id), ["room-1": "甲"])
    }

    func testOutlierRequiresBothModelsAndAChangedLabelCannotRejectOrSave() async throws {
        let (one, _, _, _, _) = try await supplement(both: false)
        XCTAssertNil(one.check)
        XCTAssertTrue(one.canSubmitBatch)
        let (model, bank, repo, id, preferences) = try await supplement(count: 3)
        let check = try XCTUnwrap(model.check)
        XCTAssertNil(check.replacement)
        try repo.setSpeakerDisplayName(meetingID: id, speakerID: "room-1", displayName: "乙")
        model.skipComparison()
        XCTAssertFalse(preferences.hasRejectedVoice(check.disputed.question.key))
        XCTAssertFalse(model.canSubmitBatch)
        XCTAssertEqual(bank.load()[0].vectors.count, 1)
    }

    func testNamedDualAgreementRequiresIndependentSourceAndClearLead() async throws {
        let bank = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: bank,extractor: LessonExtractor(),enabled: true)
        let m = UUID(), src = source(m,18)
        try await library.enroll(name: "甲",samples: original,consent: true,source: source(m))
        let profiles = try await library.summaries()
        let observed = try await library.observe(samples: example)
        let o = try XCTUnwrap(observed)
        XCTAssertEqual(VoiceLearning.automatic(o,speech: 7.5,source: src,label: "甲",profiles: profiles),profiles[0].id)
        XCTAssertNil(VoiceLearning.automatic(o,speech: 7.5,source: src,label: nil,profiles: profiles))
        XCTAssertNil(VoiceLearning.automatic(o,speech: 7.5,source: src,label: "乙",profiles: profiles))
        XCTAssertNil(VoiceLearning.automatic(o,speech: 5,source: src,label: "甲",profiles: profiles))
        XCTAssertFalse(VoiceLearning.eligibleSource(source(m,6),profiles: profiles))
        XCTAssertFalse(VoiceLearning.eligibleSource(.init(meetingID: m,track: .system,start: 0,end: 8),profiles: profiles))
        let rival = VoiceprintProfileSummary(id: UUID(),name: "乙")
        for score in [VoiceEvidenceScore(id: rival.id,primary: 0.70,secondary: 0.1),
                      .init(id: rival.id,primary: 0.2,secondary: 0.7),
                      .init(id: rival.id,primary: 0.1,secondary: nil)] {
            let mixed = VoiceObservation(revision: o.revision,direct: o.direct,scores: o.scores+[score],
                                         primary: o.primary,secondary: o.secondary,repeated: [])
            XCTAssertNil(VoiceLearning.automatic(mixed,speech: 7.5,source: src,label: "甲",profiles: profiles+[rival]))
        }
    }

    func testBatchChecksConsentUndoStaleAndAtomicFailure() async throws {
        let bank = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: bank,extractor: LessonExtractor(),enabled: true)
        try await library.enroll(name: "甲",samples: original,consent: true,source: source(UUID()))
        let o = try await library.observe(samples: example)
        let a = VerifiedVoiceAddition(label: "甲",source: source(UUID()),observation: try XCTUnwrap(o),speech: 7.5)
        do { _ = try await library.addVerified([a],consent: false); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError,.consentRequired) }
        do { _ = try await library.addVerified([a,a],consent: true); XCTFail() } catch {}
        XCTAssertEqual(bank.state.withLock { $0.saves },1)
        bank.state.withLock { $0.failSave = true }
        do { _ = try await library.addVerified([a],consent: true); XCTFail() } catch {}
        XCTAssertEqual(bank.load().first?.vectors.count,1)
        bank.state.withLock { $0.failSave = false }
        let token = try await library.addVerified([a],consent: true)
        XCTAssertEqual(bank.load().first?.vectors.count,2)
        try await library.undoLearning(token)
        XCTAssertEqual(bank.load().first?.vectors.count,1)
        do { _ = try await library.addVerified([a],consent: true); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError,.staleOperation) }
    }

    func testQuestionCanWaitOrSkipAcrossReopenAndDoesNotSilentlyName() async throws {
        let repo = try MeetingRepository.inMemory()
        let id = try meeting(repo)
        let settings = settings(), bank = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: bank,extractor: LessonExtractor(),enabled: true)
        try await library.enroll(name: "甲",samples: original,consent: true,source: source(UUID()))
        let reader = VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: example,startingAt: 0)]))
        func panel() -> VoiceLearningModel {
            VoiceLearningModel(repository: repo,library: library,reader: reader,settings: settings,preferred: id)
        }
        let first = panel()
        first.prepare()
        await first.job?.value
        let card = try XCTUnwrap(first.current)
        XCTAssertTrue(first.automatic.isEmpty)
        first.chosen = bank.load()[0].id
        first.consent = true
        first.addOne()
        first.labelOnly()
        XCTAssertEqual(bank.state.withLock { $0.saves },1)
        XCTAssertTrue(try repo.speakerDisplayNames(meetingID: id).isEmpty)
        first.skip(later: true)
        XCTAssertTrue(settings.questionHidden(card.question.groupKey))
        XCTAssertFalse(settings.questionHidden(card.question.groupKey,now: Date().addingTimeInterval(86500)))
        let next = panel()
        next.prepare()
        await next.job?.value
        XCTAssertNil(next.current)
        next.load(id,includeDeferred: true)
        await next.job?.value
        XCTAssertNotNil(next.current)
        next.skip(later: false)
        next.load(id,includeDeferred: true)
        await next.job?.value
        XCTAssertNil(next.current)
    }
}

extension VoiceLearningTests {
    func testNamedMeetingCanSupplementAndUndoWithoutTranscriptMutation() async throws {
        let repo = try MeetingRepository.inMemory()
        let id = try meeting(repo)
        try repo.setSpeakerDisplayName(meetingID: id,speakerID: "room-1",displayName: "甲")
        let version = try repo.meeting(id: id).contentRevision
        let bank = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: bank,extractor: LessonExtractor(),enabled: true)
        try await library.enroll(name: "甲",samples: original,consent: true,source: source(UUID()))
        let reader = VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: example,startingAt: 0)]))
        let model = VoiceLearningModel(repository: repo,library: library,reader: reader,settings: settings(),preferred: id)
        model.prepare()
        await model.job?.value
        XCTAssertEqual(model.automatic.count,1)
        model.addAutomatic()
        XCTAssertEqual(bank.load().first?.vectors.count,1)
        model.consent = true
        model.addAutomatic()
        await model.job?.value
        XCTAssertEqual(bank.load().first?.vectors.count,2)
        XCTAssertEqual(try repo.meeting(id: id).contentRevision,version)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID: id),["room-1":"甲"])
        model.undo()
        await model.job?.value
        XCTAssertEqual(bank.load().first?.vectors.count,1)
        model.load(id,deep: true)
        await model.job?.value
        try repo.setSpeakerDisplayName(meetingID: id,speakerID: "room-1",displayName: "乙")
        model.consent = true
        model.addAutomatic()
        await model.job?.value
        XCTAssertEqual(bank.load().first?.vectors.count,1)
    }

    func testFairnessDeepScanCapAndShortlist() {
        let m = UUID()
        var questions = [VoiceQuestion]()
        for group in ["a","b","c"] {
            for index in 0..<220 {
                let start = Double(index * 10)
                let turn = TranscriptDisplayTurn(canonicalEntryID: UUID(),correctionID: nil,
                    transcriptIDs: [UUID()],startTime: start,endTime: start+8,text: "发言",
                    speakerID: group,source: .room,isHighlighted: false,attributionStatus: .attributed)
                questions.append(.init(turn: turn,source: source(m,start),label: nil,speaker: group))
            }
        }
        let quick = VoiceLearning.rounds(questions)
        XCTAssertEqual(quick.count,36)
        XCTAssertEqual(quick.prefix(3).map(\.speaker),["a","b","c"])
        let deep = VoiceLearning.rounds(questions,limit: 480,perSpeaker: 200)
        XCTAssertEqual(deep.count,480)
        let cards = VoiceLearning.shortlist(quick.map {
            .init(question: $0,suggestion: nil,alternatives: [],verified: nil,rank: Float($0.source.startMS))
        })
        XCTAssertEqual(cards.count,9)
        XCTAssertEqual(cards.filter { $0.question.speaker == "a" }.count,3)
        XCTAssertEqual(cards.first?.question.source.startMS,110000)
    }
}
