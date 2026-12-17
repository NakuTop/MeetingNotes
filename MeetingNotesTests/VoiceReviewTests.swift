import XCTest
@testable import MeetingNotes

@MainActor
final class VoiceReviewTests: XCTestCase {
    private let audio = Array(repeating: Float(0.05), count: 80_000)
    private func src(_ meeting: UUID) -> VoiceSampleSource {
        .init(meetingID: meeting, track: .master, start: 0, end: 5)
    }

    func testCrossMeetingReferencesDropUnknownAndSameMeetingWithoutReorderingEvidence() throws {
        let target = UUID(), elsewhere = UUID()
        let first = [Float](repeating: 1, count: 256)
        let second = [Float](repeating: 2, count: 256)
        let records = [src(target), nil, src(elsewhere), src(target)].map { x in
            VoiceSampleRecord(id: UUID(), source: x, learned: .now, seconds: 5, verifierID: nil, verification: nil)
        }
        let original = LocalVoiceprintProfile(id: UUID(), name: "A", modelID: VoiceprintEmbedding.currentModelID,
            embedding: first, speechSeconds: 5, createdAt: .now, records: records,
            additionalEmbeddings: [first,second,first])
        let filtered = try XCTUnwrap(original.outside(target))
        XCTAssertEqual(filtered.vectors, [second])
        XCTAssertEqual(filtered.records?.map(\.id), [records[2].id])
        XCTAssertEqual(original.records?.count, 4)
        XCTAssertNil(filtered.outside(elsewhere))
        var legacy = original
        legacy.records = nil
        XCTAssertNil(legacy.outside(target))
    }

    func testReviewDoesNotReuseTrainingOrUntraceableProfilesOrWriteToLibrary() async throws {
        let bank = VoiceprintTestStore(), id = UUID()
        let library = LocalVoiceprintLibrary(store: bank, extractor: VoiceprintTestExtractor(), enabled: true)
        try await library.enroll(name: "甲", samples: audio, consent: true, source: src(id))
        try await library.enroll(name: "乙", samples: audio, consent: true)
        let count = bank.state.withLock { $0.saves }
        let same = try await library.suggest(samples: audio, excludingMeeting: id)
        let other = try await library.suggest(samples: audio, excludingMeeting: UUID())
        let regular = try await library.suggest(samples: audio)
        XCTAssertNil(same)
        XCTAssertEqual(other?.name, "甲")
        XCTAssertNil(regular)
        XCTAssertEqual(count, bank.state.withLock { $0.saves })
    }

    func testBlindScoringTreatsMissingOutsideAndUnknownSeparately() throws {
        let a = UUID(), b = UUID()
        let predictions: [UUID?] = [a, b, nil, b, nil, a]
        let clips = predictions.map {
            VoiceReviewClip(id: UUID(), source: src(UUID()), group: "room-1", automatic: false, prediction: $0)
        }
        let stats = VoiceReviewStats(clips, decisions: [clips[0].id: .known(a), clips[1].id: .known(a),
            clips[2].id: .known(b), clips[3].id: .other, clips[4].id: .other])
        XCTAssertEqual(stats.checked, 5)
        XCTAssertEqual(stats.correct, 1)
        XCTAssertEqual(stats.wrong, 1)
        XCTAssertEqual(stats.missing, 1)
        XCTAssertEqual(stats.outside, 1)
        XCTAssertEqual(stats.rejected, 1)
        XCTAssertEqual(stats.known, 3)
        XCTAssertEqual(stats.proposed, 3)
        XCTAssertEqual(try XCTUnwrap(stats.knownAccuracy), 1.0/3.0, accuracy: 0.001)
        XCTAssertNil(VoiceReviewStats(clips, decisions: [:]).knownAccuracy)
        XCTAssertEqual(VoiceReviewStats(clips, decisions: [:]).checked, 0)
    }

    func testExpandedPlanDistinctFromAutomaticAndRejectsUnsafeSpeech() throws {
        let id = UUID()
        let entries = (0..<25).map { i -> CanonicalTranscriptEntry in
            let key = UUID(), start = Double(i*20)
            return .init(id: key, transcriptIDs: [key], startTime: start, endTime: start + 11,
                text: "x", speakerID: "remote-1", source: .system, isManuallyEdited: false,
                attributionStatus: i == 0 ? .overlapping : .attributed, sourceEvidence: i == 2 ? .possibleEcho : nil)
        }
        let unsafe: Set<UUID> = [entries[1].id]
        let standard = VoiceReviewPlan.clips(meeting: id, entries: entries, unsafe: unsafe, online: true, extended: false)
        let expanded = VoiceReviewPlan.clips(meeting: id, entries: entries, unsafe: unsafe, online: true, extended: true)
        XCTAssertEqual(standard.count, 3)
        XCTAssertEqual(expanded.filter(\.automatic), standard)
        XCTAssertEqual(Set(expanded.map(\.id)).count, 13)
        XCTAssertTrue(expanded.allSatisfy { $0.source.track == .system && $0.source.startMS >= 60_000 })
    }

    private func meeting(_ repo: MeetingRepository) throws -> UUID {
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        try repo.appendTranscript(meetingID: id, start: 0, end: 5, text: "x", speakerID: "room-1")
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 5)
        return id
    }

    func testReviewScansOneMeetingAndClearsVerdictsWithoutRelabeling() async throws {
        let repo = try MeetingRepository.inMemory()
        let enrollment = try meeting(repo), test = try meeting(repo)
        let bank = VoiceprintTestStore()
        let lib = LocalVoiceprintLibrary(store: bank, extractor: VoiceprintTestExtractor(), enabled: true)
        try await lib.enroll(name: "甲", samples: audio, consent: true, source: src(enrollment))
        let reader = VoiceprintTestReader([.init(samples: audio, startingAt: 0)])
        let review = VoiceReviewModel(repository: repo, library: lib, reader: .init(reader: reader))
        review.prepare(profiles: try await lib.summaries())
        XCTAssertEqual(review.target, test)
        review.start()
        await review.scan?.value
        let clip = try XCTUnwrap(review.clips.first)
        let own = try XCTUnwrap(bank.load().first)
        XCTAssertEqual(clip.prediction, own.id)
        XCTAssertEqual(review.stats.checked, 0)
        review.judge(clip.id, as: .known(own.id))
        XCTAssertEqual(review.stats.correct, 1)
        review.reset()
        XCTAssertEqual(review.stats.checked, 0)
        review.target = enrollment
        review.start()
        await review.scan?.value
        XCTAssertNotNil(review.notice)
        XCTAssertTrue(review.clips.isEmpty)
        XCTAssertTrue(try repo.speakerDisplayNames(meetingID: test).isEmpty)
        XCTAssertEqual(bank.state.withLock { $0.saves }, 1)
    }

    func testCancellationCannotRepopulateDecisionList() async throws {
        let repo = try MeetingRepository.inMemory()
        let training = try meeting(repo), test = try meeting(repo)
        let bank = VoiceprintTestStore()
        let seed = LocalVoiceprintLibrary(store: bank, extractor: VoiceprintTestExtractor(), enabled: true)
        try await seed.enroll(name: "甲", samples: audio, consent: true, source: src(training))
        let blocker = VoiceprintBlockedExtractor()
        let lib = LocalVoiceprintLibrary(store: bank, extractor: blocker, enabled: true)
        let reader = VoiceprintTestReader([.init(samples: audio, startingAt: 0)])
        let review = VoiceReviewModel(repository: repo, library: lib, reader: .init(reader: reader))
        review.prepare(profiles: try await lib.summaries())
        XCTAssertEqual(review.target, test)
        review.start()
        let pending = review.scan
        await blocker.waitUntilEntered()
        review.reset()
        await blocker.release()
        await pending?.value
        XCTAssertTrue(review.clips.isEmpty)
        XCTAssertFalse(review.running)
        XCTAssertEqual(review.scanned, 0)
    }
}
