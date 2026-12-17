import XCTest
@testable import MeetingNotes

private actor VerificationProbe: VoiceprintExtracting {
    private var angles: [(Double,Double)]
    init(_ angles: [(Double,Double)]) { self.angles = angles }
    func extractVoiceprint(samples: [Float]) throws -> VoiceprintEmbedding {
        guard !angles.isEmpty else { throw VoiceprintError.invalidEmbedding }
        let (a,b) = angles.removeFirst()
        return .init(values: [Float(cos(a)),Float(sin(a))] + Array(repeating:0,count:254), speechSeconds:5,
            verification:[Float(cos(b)),Float(sin(b))] + Array(repeating:0,count:190))
    }
}

@MainActor
final class SpeakerUpgradeTests: XCTestCase {
    private let pcm = [Float](repeating: 0.04, count: 80_000)
    private func source(_ id: UUID, _ start: Double = 0) -> VoiceSampleSource {
        .init(meetingID: id, track: .master, start: start, end: start + 5)
    }

    func testQwenOptInWAVAndTurnParsing() throws {
        XCTAssertEqual(RecordingASR.current, .local)
        let url = try XCTUnwrap(BailianASR.endpoint(workspace: "ws-test", region: "cn-beijing"))
        let cloud = BailianASR(url: url, key: "fixture", terms: ["示范"], enhanced: true)
        let request = try cloud.qwenRequest(pcm)
        XCTAssertEqual(request.url?.absoluteString, "https://ws-test.cn-beijing.maas.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String:Any])
        XCTAssertEqual(body["model"] as? String, "qwen-audio-3.1-asr-flash")
        XCTAssertEqual((body["parameters"] as? [String:Any])?["speaker_diarization_enabled"] as? Bool, true)
        XCTAssertEqual(BailianASR.wav(pcm).count, 44 + pcm.count * 2)
        let response = Data(#"{"output":{"sentences":[{"text":"今天。今天","begin_time":0,"end_time":2000,"speaker_id":0,"words":[{"text":"今天","begin_time":0,"end_time":930,"speaker_id":0},{"text":"今天","begin_time":1000,"end_time":2000,"speaker_id":1}]}]}}"#.utf8)
        let rows = try QwenResult.decode(response, offset: 30, duration: 2)
        XCTAssertEqual(rows.map(\.startTime), [30,31])
        XCTAssertEqual(rows.map { $0.cloudSpeaker?.number }, [0,1])
        XCTAssertEqual(TranscriptMerger().merge(rows).map(\.text).joined(), "今天。今天")
        XCTAssertEqual(TranscriptMerger().merge(rows).map(\.cloudSpeaker), rows.map(\.cloudSpeaker))
        let next = try QwenResult.decode(response, offset: 32, duration: 2)
        XCTAssertNotEqual(rows.first?.cloudSpeaker, next.first?.cloudSpeaker)
        XCTAssertThrowsError(try QwenResult.decode(Data(#"{"output":{"sentences":[{"begin_time":0,"text":"未完成"}]}}"#.utf8),
                                                   offset: 0, duration: 2))
    }

    func testAlignAcrossRequestsAndDoNotMergeCompetingCloudSpeakers() throws {
        let a = UUID(), b = UUID()
        func row(_ i: Int, _ request: UUID, _ speaker: Int) -> TranscriptDraft {
            .init(startTime: Double(i), endTime: Double(i+1), text: "发言\(i)", cloudSpeaker: .init(request: request, number: speaker))
        }
        let drafts = [row(0,a,0),row(1,a,1),row(2,b,0),row(3,b,1),row(4,b,2),row(5,b,0)]
        let intervals: [SpeakerInterval] = [
            .init(rawSpeakerID: "甲", startTime: 0, endTime: 1),
            .init(rawSpeakerID: "乙", startTime: 1, endTime: 3),
            .init(rawSpeakerID: "甲", startTime: 3, endTime: 6),
            .init(rawSpeakerID: "乙", startTime: 5, endTime: 6)]
        let rows = SpeakerIntervalAssigner().assign(drafts, intervals: intervals, speakerPrefix: "room", source: .room)
        XCTAssertEqual(rows[0].speakerID, rows[3].speakerID)
        XCTAssertEqual(rows[1].speakerID, rows[2].speakerID)
        XCTAssertNotEqual(rows[3].speakerID, rows[4].speakerID)
        XCTAssertEqual(rows[4].attributionStatus,.inferred)
        XCTAssertEqual(rows[5].attributionStatus,.overlapping)
    }

    func testSecondaryVerifierRejectsImpostorAndRetainsOriginalVectors() async throws {
        let store = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: store, extractor: VerificationProbe([(0,0),(0.1,1.6),(0.1,0.1)]), enabled: true)
        try await library.enroll(name:"甲",samples:pcm,consent:true,source:source(UUID()))
        let impostor = try await library.suggest(samples:pcm)
        let owner = try await library.suggest(samples:pcm)
        XCTAssertNil(impostor)
        XCTAssertEqual(owner?.name, "甲")
        XCTAssertEqual(store.load().first?.embedding.count,256)
        XCTAssertEqual(store.load().first?.records?.first?.verification?.count,192)
    }

    func testSampleCorrectionIsAtomicReversibleAndSourceLimited() async throws {
        let id = UUID(), store = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store:store,extractor:VerificationProbe([(0,0),(0.2,0.1),(0,0),(0,0)]),enabled:true)
        try await library.enroll(name:"甲",samples:pcm,consent:true,source:source(id))
        let first = try XCTUnwrap(store.load().first)
        try await library.supplement(id:first.id,samples:pcm,consent:true,source:source(id,15))
        do {
            _ = try await library.learn(name:"乙",samples:pcm,consent:false,source:source(id),correcting:true)
            XCTFail()
        } catch { XCTAssertEqual(error as? VoiceprintError,.consentRequired) }
        store.state.withLock { $0.failSave = true }
        do {
            _ = try await library.learn(name:"乙",samples:pcm,consent:true,source:source(id),correcting:true)
            XCTFail()
        } catch { XCTAssertEqual(error as? VoiceprintError,.storageUnavailable) }
        XCTAssertEqual(store.load().first?.records?.count,2)
        store.state.withLock { $0.failSave = false }
        let change = try await library.learn(name:"乙",samples:pcm,consent:true,source:source(id),correcting:true)
        XCTAssertEqual(store.load().map(\.name), ["甲","乙"])
        XCTAssertEqual(store.load().first?.records?.first?.source,source(id,15))
        try await library.undoLearning(change)
        XCTAssertEqual(store.load().count,1)
        XCTAssertEqual(store.load().first?.vectors.count,2)
        let removal = try await library.removeSample(profile:first.id,sample:XCTUnwrap(first.records?.first?.id))
        XCTAssertEqual(store.load().first?.vectors.count,1)
        try await library.deleteAll()
        do { try await library.undoLearning(removal); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError,.staleOperation) }
    }
    func testMinutesNeverRevealANameForInferredOrOverlappingSpeech() throws {
        let repo = try MeetingRepository.inMemory()
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        try repo.appendTranscript(meetingID: id, start: 0, end: 5, text: "这件事交给我", speakerID: "room-1")
        let row = try XCTUnwrap(repo.transcripts(meetingID:id).first)
        let meeting = try repo.meeting(id:id)
        try repo.setSpeakerDisplayName(meetingID:id,speakerID:"room-1",displayName:"甲")
        row.attributionStatus = .inferred
        XCTAssertEqual(TranscriptSpeakerLabelPolicy.label(speakerID: "room-1", source: .room,
            customNames: ["room-1":"甲"], attributionStatus:.inferred), "甲（推测）")
        XCTAssertEqual(MeetingDocumentInputBuilder.speech(for:meeting).first?.speakerLabel,"待确认")
        row.attributionStatus = .overlapping
        XCTAssertEqual(MeetingDocumentInputBuilder.speech(for:meeting).first?.speakerLabel,"多人同时发言")
        row.attributionStatus = .manuallyAssigned
        XCTAssertEqual(MeetingDocumentInputBuilder.speech(for:meeting).first?.speakerLabel,"甲")
    }

    func testPackagedReDimNetRunsLocallyAndReturnsNormalizedVoice() async throws {
        let verifier = ReDimNetVerifier()
        let signal = (0..<96_000).map { i -> Float in
            let t = Double(i) / 16_000
            return Float(0.09 * sin(2 * Double.pi * (140 + 9 * sin(t)) * t))
        }
        let vector = try await verifier.embedding(signal)
        XCTAssertEqual(vector.count,192)
        XCTAssertEqual(VoiceprintQuality.similarity(vector,vector),1,accuracy:0.0001)
        XCTAssertEqual(try ReDimNetVerifier.window(Array(signal.prefix(80_000))).count,96_000)
        XCTAssertThrowsError(try ReDimNetVerifier.window([Float](repeating:0,count:96_000)))
    }

    private func legacyProfile() -> LocalVoiceprintProfile {
        LocalVoiceprintProfile(id: UUID(), name: "甲", modelID: VoiceprintEmbedding.currentModelID,
            embedding: [1] + Array(repeating: 0, count: 255), speechSeconds: 5, createdAt: .now)
    }

    func testConfirmedRoomClipCanBeAddedButCannotSilentlyNameSpeaker() async throws {
        let store = VoiceprintTestStore(), id = UUID()
        let room = (acos(0.49), acos(0.62))
        let library = LocalVoiceprintLibrary(store: store, extractor: VerificationProbe([(0,0),room,room]), enabled: true)
        try await library.enroll(name: "甲", samples: pcm, consent: true, source: source(id))
        let original = try XCTUnwrap(store.load().first)
        let suggestion = try await library.suggest(samples: pcm)
        XCTAssertEqual(suggestion?.name, "甲")
        XCTAssertEqual(suggestion?.needsListening, true)
        XCTAssertEqual(store.load().first?.vectors.count, 1)
        do {
            try await library.supplement(id: original.id, samples: pcm, consent: true, source: source(id))
            XCTFail("duplicate")
        } catch VoiceprintError.duplicateSample {}
        do {
            try await library.enroll(name: "乙", samples: pcm, consent: true, source: source(id))
            XCTFail("owned clip")
        } catch VoiceprintError.ownedByAnother {}
        try await library.supplement(id: original.id, samples: pcm, consent: true, source: source(id, 8))
        XCTAssertEqual(store.load().first?.vectors.count, 2)
        XCTAssertEqual(store.load().first?.embedding, original.embedding)
    }

    func testRoomMatchRequiresIndependentEvidenceAndClearLead() async throws {
        let store = VoiceprintTestStore(), id = UUID()
        let probe = VerificationProbe([(0,0),(2,1.8),(1,0.9),(1,0.9),(0.05,1.5)])
        let library = LocalVoiceprintLibrary(store: store, extractor: probe, enabled: true)
        try await library.enroll(name: "甲", samples: pcm, consent: true, source: source(id))
        try await library.enroll(name: "乙", samples: pcm, consent: true, source: source(id,6))
        let first = try XCTUnwrap(store.load().first)
        let tie = try await library.suggest(samples: pcm)
        XCTAssertNil(tie)
        do {
            try await library.supplement(id: first.id, samples: pcm, consent: true, source: source(id,13))
            XCTFail("ambiguous")
        } catch VoiceprintError.competingVoice {}
        do {
            try await library.supplement(id: first.id, samples: pcm, consent: true, source: source(id,23))
            XCTFail("secondary disagrees")
        } catch VoiceprintError.verificationMismatch {}
        XCTAssertEqual(store.load().map { $0.vectors.count }, [1,1])
    }

    func testOldSampleCanGainVerifierWithoutConsumingSlotAndUndoRestoresIt() async throws {
        let store = VoiceprintTestStore(), profile = legacyProfile(), id = UUID()
        try store.save([profile])
        let library = LocalVoiceprintLibrary(store: store, extractor: VerificationProbe([(0,0)]), enabled: true)
        let summaries = try await library.summaries()
        let change = try await library.learn(name: profile.name, samples: pcm, consent: true,
                                             source: source(id), addingTo: profile.id)
        let after = try XCTUnwrap(store.load().first)
        XCTAssertEqual(after.vectors, profile.vectors)
        XCTAssertEqual(after.records?.first?.id, summaries.first?.samples.first?.id)
        XCTAssertEqual(after.records?.first?.verification?.count, 192)
        XCTAssertEqual(after.records?.first?.learned, profile.createdAt)
        try await library.undoLearning(change)
        XCTAssertNil(store.load().first?.records?.first?.verification)
        XCTAssertEqual(store.load().first?.vectors, profile.vectors)
    }

    func testOldVoiceRequiresTwoDistinctConfirmationsAndSavesOnlySecond() async throws {
        let store = VoiceprintTestStore(), profile = legacyProfile(), id = UUID()
        try store.save([profile])
        let library = LocalVoiceprintLibrary(store: store, extractor: VerificationProbe([(1,0),(1,0),(1.1,0.1)]), enabled: true)
        for (start, expected) in [(0.0,VoiceprintError.legacyNeedsAnother),(4.0,.legacySameClip)] {
            do {
                try await library.supplement(id: profile.id, samples: pcm, consent: true, source: source(id,start))
                XCTFail("cannot write pending clip")
            } catch { XCTAssertEqual(error as? VoiceprintError, expected) }
            XCTAssertNil(store.load().first?.records)
        }
        try await library.supplement(id: profile.id, samples: pcm, consent: true, source: source(id,8))
        XCTAssertEqual(store.load().first?.embedding, profile.embedding)
        XCTAssertEqual(store.load().first?.vectors.count, 2)
        XCTAssertEqual(store.load().first?.records?.last?.source, source(id,8))
    }

    func testLegacyPairMustAgreeAndIsClearedOnDisable() async throws {
        let store = VoiceprintTestStore(), profile = legacyProfile(), id = UUID()
        try store.save([profile])
        let probe = VerificationProbe([(1,0),(1,1.7),(1,0),(1,0.1),(1.5,0)])
        let library = LocalVoiceprintLibrary(store: store, extractor: probe, enabled: true)
        let expected: [VoiceprintError] = [.legacyNeedsAnother,.legacyMismatch,.legacyNeedsAnother,
                                           .legacyNeedsAnother,.legacyWeak]
        for (i, reason) in expected.enumerated() {
            if i == 3 {
                await library.setEnabled(false)
                await library.setEnabled(true)
            }
            do {
                try await library.supplement(id: profile.id, samples: pcm, consent: true, source: source(id,Double(i*8)))
                XCTFail("unverified")
            } catch { XCTAssertEqual(error as? VoiceprintError, reason) }
        }
        XCTAssertNil(store.load().first?.records)
    }
}
