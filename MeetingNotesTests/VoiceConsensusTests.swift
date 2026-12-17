import XCTest
@testable import MeetingNotes

private struct ConsensusExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) -> VoiceprintEmbedding {
        // Two clear witnesses and a third clip where the primary alone misses.
        let x: Float = samples[0] < 0.08 ? 0.73 : 0.32
        return .init(values: [x, sqrt(1-x*x)] + Array(repeating: 0, count: 254),
                     speechSeconds: 5, verification: [1] + Array(repeating: 0, count: 191))
    }
}

@MainActor
final class VoiceConsensusTests: XCTestCase {
    private let known = UUID(), other = UUID(), revision = UUID(), meeting = UUID()

    private func trial(_ start: Double, vote: UUID? = nil, group: String = "a",
                       track: AudioTrack = .master, session: UUID? = nil, token: UUID? = nil,
                       repeated: Bool = true, competing: Float = 0.41, rival: Float? = 0.2, strength: Float = 0.7,
                       inherited: Bool = false) -> VoiceTrial {
        let direct = vote.map {
            VoiceprintSuggestion(profileID: $0, name: "甲", similarity: 0.71,
                                 revision: token ?? revision, groupSupported: inherited)
        }
        let scores: [VoiceEvidenceScore] = [
            .init(id: known, primary: vote == nil ? 0.32 : 0.71, secondary: strength),
            .init(id: other, primary: competing, secondary: rival)
        ]
        let observation = VoiceObservation(revision: token ?? revision, direct: direct, scores: scores,
            primary: [1,0], secondary: [1,0], repeated: repeated ? [known] : [])
        return .init(id: UUID(), group: group, source: .init(meetingID: session ?? meeting, track: track,
            start: start, end: start + 5), observation: observation)
    }

    func testOnlyAddsUnresolvedClipsWithTwoOriginalVotes() throws {
        let a = trial(0, vote: known), b = trial(6, vote: known), c = trial(13)
        let result = VoiceConsensus.additions([c,a,b])
        XCTAssertEqual(result.count, 1)
        let item = try XCTUnwrap(result[c.id])
        XCTAssertEqual(item.profileID, known)
        XCTAssertTrue(item.groupSupported)
        XCTAssertTrue(item.needsListening)
        XCTAssertTrue(VoiceConsensus.additions([a,c,trial(20)]).isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,trial(6,vote: known,inherited: true),c]).isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,b,c,trial(20,vote: other)]).isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,b,c,trial(20,token: UUID())]).isEmpty)
    }

    func testOverlapTrackRevisionAndWeakOrSingleEnrollmentBlockSupport() {
        let a = trial(0, vote: known), b = trial(6, vote: known)
        for c in [trial(4),trial(11.1),trial(14, group: "b"),trial(14,track: .system),
                  trial(14,session: UUID()),trial(14,token: UUID()),trial(14,repeated: false),
                  trial(14,competing: 0.66),trial(14,competing: 0.76),
                  trial(14,rival: nil),trial(14,rival: 0.61),trial(14,strength: 0.60)] {
            XCTAssertTrue(VoiceConsensus.additions([a,b,c]).isEmpty)
        }
        XCTAssertTrue(VoiceConsensus.additions([a,a,trial(13)]).isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,trial(3,vote: known),trial(13)]).isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,b,trial(13)]) { _,_ in (0.2,0.99) }.isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,b,trial(13)]) { _,_ in (0.9,0.5) }.isEmpty)
        XCTAssertTrue(VoiceConsensus.additions([a,b,trial(13)]) { _,_ in nil }.isEmpty)
    }

    func testAmbiguityIsExcludedFromPredictionsAndReviewCounts() {
        let c = trial(15,rival: 0.68)
        XCTAssertEqual(Set(c.observation.reviewAlternatives),[known,other])
        XCTAssertTrue(VoiceConsensus.additions([trial(0,vote: known),trial(6,vote: known),c]).isEmpty)
        let clip = VoiceReviewClip(id: c.id, source: c.source, group: c.group, automatic: false,
                                   alternatives: c.observation.reviewAlternatives)
        let stats = VoiceReviewStats([clip], decisions: [c.id: .known(known)])
        XCTAssertEqual(stats.missing, 1)
        XCTAssertEqual(stats.proposed, 0)
    }

    private func turn(_ start: Double) -> TranscriptDisplayTurn {
        .init(canonicalEntryID: UUID(), correctionID: nil, transcriptIDs: [UUID()], startTime: start,
              endTime: start+5, text: "测试", speakerID: "a", source: .room, isHighlighted: false,
              attributionStatus: .attributed)
    }

    func testManualScanSharesCappedReviewWindowsAndDoesNotExpandAutomatic() {
        let turns = (0..<24).map { turn(Double($0 * 10)) }
        let g = VoiceGroup(id: "a", source: .room, first: turns[0], windows: turns)
        XCTAssertEqual(g.automatic.count, 3)
        XCTAssertEqual(g.reviewWindows.count, 13)
        XCTAssertEqual(Array(g.reviewWindows.prefix(3)), g.automatic)
        XCTAssertEqual(Set(g.reviewWindows.map(\.id)).count, 13)
        XCTAssertTrue(g.reviewWindows.contains { $0.startTime > 200 })
    }

    func testReaderThroughSelectionExcludesSelfAndNeverSaves() async throws {
        let store = VoiceprintTestStore()
        let reference = UUID()
        let vector: [Float] = [1] + Array(repeating: 0, count: 255)
        let records = [0.0,10.0].map { start in
            VoiceSampleRecord(id: UUID(), source: .init(meetingID: reference, track: .master,
                start: start, end: start+5), learned: .now, seconds: 5, verifierID: VoiceprintEmbedding.verifierID,
                verification: [1] + Array(repeating: 0, count: 191))
        }
        try store.save([.init(id: known, name: "甲", modelID: VoiceprintEmbedding.currentModelID,
                              embedding: vector, speechSeconds: 5, createdAt: .now, records: records,
                              additionalEmbeddings: [vector])])
        let library = LocalVoiceprintLibrary(store: store, extractor: ConsensusExtractor(), enabled: true)
        let turns = [turn(0),turn(6),turn(12)]
        let fake = VoiceprintTestReader(turns.map { .init(samples: Array(repeating: $0.startTime < 10 ? 0.05 : 0.1,
                                                                           count: 80000), startingAt: $0.startTime) })
        let reader = VoiceprintClipReader(reader: fake)
        let first = try await reader.scan(meetingID: meeting, track: .master, turns: turns, library: library)
        XCTAssertEqual(first.count,2)
        let more = try await reader.scan(meetingID: meeting, track: .master, turns: turns, library: library, extended: true)
        XCTAssertEqual(more.count,3)
        let votes = turns.compactMap { t in more[t.id].map { (t,$0) } }
        let candidate = try XCTUnwrap(FamiliarVoice.decide(votes, expected: 3))
        XCTAssertTrue(candidate.suggestion.groupSupported)
        XCTAssertEqual(candidate.selected([]), Array(turns.prefix(2)))
        XCTAssertEqual(candidate.selected([turns[2].id]),turns)
        let same = try await reader.scan(meetingID: reference, track: .master, turns: turns, library: library, extended: true)
        XCTAssertTrue(same.isEmpty)
        let calls = await fake.calls
        XCTAssertEqual(calls.count,3)
        XCTAssertEqual(store.state.withLock { $0.saves },1)
    }
}
