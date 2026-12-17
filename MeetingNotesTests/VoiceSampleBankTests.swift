import XCTest
@testable import MeetingNotes

private struct BankTestExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) -> VoiceprintEmbedding {
        .init(values: [0.8, 0.6] + Array(repeating: 0, count: 254), speechSeconds: 8,
              verification: [0.8, 0.6] + Array(repeating: 0, count: 190))
    }
}

@MainActor final class VoiceSampleBankTests: XCTestCase {
    private let pcm = [Float](repeating: 0.05, count: 128_000)
    private let base = [Float(1)] + Array(repeating: Float(0), count: 255)
    private func clip(_ meeting: UUID, _ i: Int, _ seconds: Double = 20, _ quality: Double? = 0.8,
                      _ track: AudioTrack = .master) -> VoiceSampleInfo {
        let t = Double(i * 22)
        return .init(id: UUID(), source: .init(meetingID: meeting, track: track, start: t, end: t + seconds),
                     learned: .now, enhanced: true, seconds: seconds, quality: quality)
    }

    private func person(_ clips: [VoiceSampleInfo]) -> LocalVoiceprintProfile {
        let records = clips.map { c in
            VoiceSampleRecord(id: c.id, source: c.source, learned: c.learned, seconds: c.seconds,
                              verifierID: VoiceprintEmbedding.verifierID,
                              verification: Array(base.prefix(192)), quality: c.quality)
        }
        return .init(id: UUID(), name: "甲", modelID: VoiceprintEmbedding.currentModelID,
                     embedding: base, speechSeconds: clips[0].seconds, createdAt: .now,
                     records: records, additionalEmbeddings: Array(repeating: base, count: clips.count - 1))
    }

    func testDurationNotClipCountAndStableTies() {
        let id = UUID()
        let samples = (0..<76).map { clip(id, $0, 4) }
        let plan = VoiceSampleBank(samples)
        XCTAssertEqual(plan.seconds, 300)
        XCTAssertEqual(plan.indices, Array(0..<75))
        XCTAssertFalse(VoiceSampleBank.admits(samples[75], to: Array(samples.prefix(75))))
        XCTAssertEqual(VoiceSampleBank(Array(samples.prefix(6))).seconds, 24)
    }

    func testClampsSpeechSkipsManualAndSuppressesOverlappingTracks() {
        let id = UUID()
        var original = clip(id, 0, 8, 0.7)
        original.seconds = 18
        var manual = clip(id, 1)
        manual.manual = true
        XCTAssertEqual(VoiceSampleBank([original, manual]).seconds, 8)
        let plan = VoiceSampleBank([original, manual, clip(id, 0, 9, 0.95, .system)])
        XCTAssertEqual(plan.indices, [2])
        XCTAssertEqual(plan.seconds, 9)
        XCTAssertEqual(plan.tracks, 1)
    }

    func testDiverseMeetingAndChannelDisplaceRepetitionButNotCleanAudio() {
        let id = UUID()
        let full = (0..<15).map { clip(id, $0) }
        let varied = full + [clip(UUID(), 0), clip(id, 18, 20, 0.8, .microphone)]
        let plan = VoiceSampleBank(varied)
        XCTAssertEqual(plan.meetings, 2)
        XCTAssertEqual(plan.tracks, 2)
        XCTAssertEqual(plan.seconds, 300)
        XCTAssertEqual(plan.indices, Array(0..<13) + [15,16])
        XCTAssertFalse(VoiceSampleBank.admits(clip(UUID(), 0, 20, 0.1, .system), to: full))
        XCTAssertTrue(VoiceSampleBank.admits(clip(id, 18, 20, 0.98), to: full))
    }

    func testReserveCannotVoteButReentersAfterMeetingExclusion() throws {
        let a = UUID(), b = UUID()
        let clips = (0..<15).map { clip(a, $0, 20, 1) } + [clip(b, 0, 20, 0.5)]
        var p = person(clips)
        let distinct = [Float(0),1] + Array(repeating: Float(0), count: 254)
        p.additionalEmbeddings?[14] = distinct
        let selected = p.matchingSet
        XCTAssertEqual(selected.records?.map(\.id), clips.dropLast().map(\.id))
        XCTAssertEqual(try VoiceEvidenceScore(profile: selected, primary: distinct, verification: nil).primary, 0)
        XCTAssertEqual(p.outside(a)?.matchingSet.embedding, distinct)
        var summary = VoiceprintProfileSummary(id: p.id, name: p.name, sampleCount: clips.count, samples: clips)
        summary.samples[15].reserve = true
        XCTAssertEqual(summary.references(excluding: a).map(\.id), [clips[15].id])
        XCTAssertEqual(p.vectors.count, 16)
    }

    func testOldMetadataDecodesWithoutInventingQualityAndBoundsArchive() throws {
        let p = person([clip(UUID(), 0, 8, nil)])
        let data = try JSONEncoder().encode(p)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"quality\""))
        let loaded = try JSONDecoder().decode(LocalVoiceprintProfile.self, from: data)
        XCTAssertNil(loaded.records?.first?.quality)
        XCTAssertEqual(loaded.matchingSet.embedding, p.embedding)
        let many = (0..<VoiceSampleBank.archiveLimit).map { clip(UUID(), $0, 4, nil) }
        XCTAssertFalse(VoiceSampleBank.admits(clip(UUID(), 0, 20, 1), to: many))
    }

    func testSixthSampleAutoLearningAndReloadUndo() async throws {
        let store = VoiceprintTestStore()
        let id = UUID()
        let p = person((0..<5).map { clip(id, $0, 8, nil) })
        try store.save([p])
        let lib = LocalVoiceprintLibrary(store: store, extractor: BankTestExtractor(), enabled: true)
        let observed = try await lib.observe(samples: pcm)
        let o = try XCTUnwrap(observed)
        let source = try XCTUnwrap(clip(UUID(), 0, 8).source)
        let token = try await lib.addVerified([.init(label: p.name, source: source, observation: o, speech: 8)],
                                              consent: true)
        let other = LocalVoiceprintLibrary(store: store, extractor: BankTestExtractor(), enabled: true)
        let saved = try await other.summaries()
        XCTAssertEqual(saved[0].activeCount, 6)
        XCTAssertEqual(saved[0].bankDescription, "48 秒 · 2 场")
        XCTAssertEqual(saved[0].samples.last?.quality, 1)
        let after = try await lib.observe(samples: pcm)
        XCTAssertGreaterThan(try XCTUnwrap(after?.scores.first?.primary), o.scores[0].primary)
        try await lib.undoLearning(token)
        let restored = try await lib.observe(samples: pcm)
        XCTAssertEqual(restored?.scores.first?.primary, o.scores[0].primary)
        XCTAssertEqual(store.load()[0].records?.map(\.id), p.records?.map(\.id))
    }

    func testFullBankPreservesAndRecoversReserveAcrossManualEnrollment() async throws {
        let store = VoiceprintTestStore()
        let id = UUID()
        let p = person((0..<15).map { clip(id, $0) })
        try store.save([p])
        let lib = LocalVoiceprintLibrary(store: store, extractor: BankTestExtractor(), enabled: true)
        try await lib.supplement(id: p.id, samples: pcm, consent: true, source: clip(UUID(), 0, 8).source)
        let updated = try await lib.summaries()[0]
        XCTAssertEqual(updated.samples.count, 16)
        XCTAssertEqual(updated.activeCount, 15)
        XCTAssertTrue(updated.samples[14].reserve)
        XCTAssertEqual(store.load()[0].records?.prefix(15).map(\.id), p.records?.map(\.id))
        _ = try await lib.removeSample(profile: p.id, sample: updated.samples[15].id)
        let restored = try await lib.summaries()[0]
        XCTAssertFalse(restored.samples.contains { $0.reserve })
        XCTAssertEqual(restored.samples.map(\.id), p.records?.map(\.id))
    }

    func testWeakLevelAndClippingReduceMeritWithoutRelaxingGate() throws {
        let good = try VoiceprintQuality.validate(samples: pcm)
        let weak = try VoiceprintQuality.validate(samples: Array(repeating: 0.008, count: pcm.count))
        var clipped = pcm
        for i in 0..<1000 { clipped[i] = 1 }
        XCTAssertLessThan(try VoiceprintQuality.validate(samples: clipped), good)
        XCTAssertLessThan(weak, good)
        XCTAssertLessThan(VoiceprintQuality.quality(signal: good, speech: 4, frames: pcm.count), good)
        for i in 1000..<2000 { clipped[i] = 1 }
        XCTAssertThrowsError(try VoiceprintQuality.validate(samples: clipped))
    }
}
