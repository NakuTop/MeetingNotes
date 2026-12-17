import XCTest
@testable import MeetingNotes

private actor SequenceExtractor: VoiceprintExtracting {
    var angles: [Double]
    init(_ angles: [Double]) { self.angles = angles }
    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        let angle = angles.removeFirst()
        return .init(values: [Float(cos(angle)), Float(sin(angle))] + [Float](repeating: 0,count:254),speechSeconds: 5)
    }
}

@MainActor
final class FamiliarVoicesTests: XCTestCase {
    private let audio = [Float](repeating: 0.05,count: 80_000)
    private func turn(_ start: Double = 0) -> TranscriptDisplayTurn {
        .init(canonicalEntryID: UUID(), correctionID: nil, transcriptIDs: [UUID()], startTime: start,
              endTime: start+5, text: "测试发言", speakerID: "room-1", source: .room, isHighlighted: false,
              attributionStatus: .attributed)
    }

    func testExtraSamplesImproveCoverageWithoutReplacingOriginal() async throws {
        let store = VoiceprintTestStore()
        let extractor = SequenceExtractor([0,0.75,0.48,0.75,1.4])
        let library = LocalVoiceprintLibrary(store: store, extractor: extractor, enabled: true)
        try await library.enroll(name: "甲", samples: audio, consent: true)
        let first = try XCTUnwrap(store.load().first)
        let before = try await library.suggest(samples: audio)
        XCTAssertNil(before)
        do { try await library.supplement(id: first.id, samples: audio, consent: false); XCTFail("requires consent") }
        catch VoiceprintError.consentRequired {}
        try await library.supplement(id: first.id, samples: audio, consent: true)
        let after = try await library.suggest(samples: audio)
        XCTAssertEqual(after?.name,"甲")
        XCTAssertEqual(store.load().first?.embedding,first.embedding)
        do { try await library.supplement(id: first.id, samples: audio, consent: true); XCTFail("reject outlier") }
        catch VoiceprintError.inconsistent {}
        let summaries = try await library.summaries()
        XCTAssertEqual(summaries.first?.sampleCount,2)
    }

    func testOlderProfileDecodesWithoutExtraVectors() throws {
        let profile = LocalVoiceprintProfile(id: UUID(), name: "乙", modelID: VoiceprintEmbedding.currentModelID,
            embedding: .init(repeating: 0.0625, count: 256), speechSeconds: 7, createdAt: .now)
        let data = try JSONEncoder().encode(profile)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("additionalEmbeddings"))
        XCTAssertNil(try JSONDecoder().decode(LocalVoiceprintProfile.self, from: data).additionalEmbeddings)
    }

    func testConflictsMissingVotesAndRevisionChangeFailClosed() {
        let id = UUID(), revision = UUID()
        let a = VoiceprintSuggestion(profileID: id, name: "甲", similarity: 0.83, revision: revision)
        let b = VoiceprintSuggestion(profileID: UUID(), name: "乙", similarity: 0.95, revision: revision)
        let changed = VoiceprintSuggestion(profileID: id, name: "甲", similarity: 0.94, revision: UUID())
        let provisional = VoiceprintSuggestion(profileID: id, name: "甲", similarity: 0.90, revision: revision, needsListening: true)
        XCTAssertNil(FamiliarVoice.decide([(turn(),provisional)], expected: 1))
        XCTAssertEqual(FamiliarVoice.decide([(turn(),a),(turn(7),provisional)], expected: 2)?.suggestion.needsListening, true)
        XCTAssertNil(FamiliarVoice.decide([(turn(),a)], expected: 1))
        XCTAssertNil(FamiliarVoice.decide([(turn(),b)], expected: 2))
        XCTAssertNil(FamiliarVoice.decide([(turn(),a),(turn(7),b)], expected: 2))
        XCTAssertNil(FamiliarVoice.decide([(turn(),a),(turn(7),changed)], expected: 2))
        XCTAssertEqual(FamiliarVoice.decide([(turn(),a),(turn(7),a)], expected: 2)?.suggestion.name,"甲")
    }

    func testSingleTrackReadForMultipleWindows() async throws {
        let fake = VoiceprintTestReader([.init(samples: audio, startingAt: 0),.init(samples: audio, startingAt: 5)])
        let reader = VoiceprintClipReader(reader: fake)
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor(),enabled: true)
        try await library.enroll(name: "甲",samples: audio,consent: true)
        let id = UUID()
        let matches = try await reader.scan(meetingID: id, track: .system, turns: [turn(),turn(5)], library: library)
        XCTAssertEqual(matches.count,2)
        let calls = await fake.calls
        XCTAssertEqual(calls.count,1)
        XCTAssertEqual(calls.first?.1,.system)
    }
}

extension FamiliarVoicesTests {
    func testPreparedNameRequiresIndependentAgreementAndNeverCountsInheritedVotes() throws {
        let token = UUID(), voice = UUID()
        let good = VoiceprintSuggestion(profileID: voice, name: "周", similarity: 0.84, revision: token,
                                        verificationSimilarity: 0.8)
        let a = turn(0), b = turn(10), c = turn(22), overlap = turn(2)
        func result(_ clips: [TranscriptDisplayTurn], _ votes: [VoiceprintSuggestion]) -> PreparedVoice? {
            PreparedVoice.choose(clips, matches: Dictionary(uniqueKeysWithValues: zip(clips.map(\.id), votes)))
        }
        let one = try XCTUnwrap(result([a], [good]))
        XCTAssertFalse(one.automatic)
        XCTAssertFalse(try XCTUnwrap(result([a,overlap], [good,good])).automatic)
        XCTAssertTrue(try XCTUnwrap(result([a,b], [good,good])).automatic)
        var weak = good
        weak.needsListening = true
        weak.independentAnchor = true
        XCTAssertFalse(try XCTUnwrap(result([a,b], [weak,weak])).automatic)
        XCTAssertTrue(try XCTUnwrap(result([a,b,c], [weak,weak,weak])).automatic)
        weak.groupSupported = true
        XCTAssertFalse(try XCTUnwrap(result([a,b], [good,weak])).automatic)
        XCTAssertTrue(try XCTUnwrap(result([a,b,c], [good,good,weak])).automatic)
        let rival = VoiceprintSuggestion(profileID: UUID(), name: "另一位", similarity: 0.96, revision: token)
        XCTAssertNil(result([a,b,c], [good,good,rival]))
        var legacy = good
        legacy.verificationSimilarity = nil
        XCTAssertFalse(try XCTUnwrap(result([a,b], [legacy,legacy])).automatic)
        XCTAssertFalse(try XCTUnwrap(result([a,b,c,turn(31),turn(40)], [good,good])).automatic)
    }

    func testAutoBadgeOnlyOnClearTurnsAndNeverChangesExplicitIdentity() throws {
        let base = TranscriptSpeakerBadge(label: "说话人 2", paletteIndex: 1, isLocalUser: false)
        for status in [SpeakerAttributionStatus.inferred, .overlapping, .uncertain, .manuallyAssigned] {
            XCTAssertEqual(TranscriptSpeakerDisplayPolicy.applyingVoice("周", to: base, status: status, evidence: nil), base)
        }
        XCTAssertEqual(TranscriptSpeakerDisplayPolicy.applyingVoice("周", to: base, status: .attributed,
                                                                    evidence: .possibleEcho), base)
        let result = try XCTUnwrap(TranscriptSpeakerDisplayPolicy.applyingVoice("周", to: base,
                                                                                status: .attributed, evidence: nil))
        XCTAssertEqual(result.label, "周（声纹）")
        XCTAssertEqual(result.paletteIndex, base.paletteIndex)
    }

    func testOneRowPerKnownPersonSplitSkipAndKeepEveryShortUnknownGroup() throws {
        let groups = (1...31).map { i -> VoiceGroup in
            var t = turn(Double(i) * 8)
            t.speakerID = "room-\(i)"
            return VoiceGroup(id: "room-\(i)", source: .room, first: t)
        }
        let vote = VoiceprintSuggestion(profileID: UUID(), name: "陈", similarity: 0.89, revision: UUID())
        let matches = ["room-1": PreparedVoice(suggestion: vote, automatic: true, clip: groups[0].first),
                       "room-2": PreparedVoice(suggestion: vote, automatic: true, clip: groups[1].first),
                       "room-3": PreparedVoice(suggestion: vote, automatic: false, clip: groups[2].first)]
        let form = VoiceRosterDraft(groups: groups, names: ["room-4":"李"], matches: matches,
                                    skipped: ["room-6"], revision: 7, libraryRevision: vote.revision, options: [])
        XCTAssertEqual(form.rows().count, 28)
        XCTAssertEqual(form.rows().last?.groups.count, 2)
        XCTAssertEqual(form.rows().last?.clips.count, 2)
        XCTAssertEqual(form.rows().first?.id, "room-3")
        let batch = form.changes(split: [], edits: ["room-31":"  林  "], ignored: ["room-5"])
        XCTAssertEqual(batch.names, ["room-1":"陈","room-2":"陈","room-31":"林"])
        XCTAssertEqual(batch.skip, ["room-5"])
        let corrected = form.changes(split: ["room-1", "room-2"], edits: ["room-2":"周"], ignored: ["room-1"])
        XCTAssertEqual(corrected.names, ["room-2":"周"])
        XCTAssertEqual(corrected.skip, ["room-1"])
        let allSkipped = form.changes(split: [], edits: [:], ignored: ["room-1"])
        XCTAssertTrue(allSkipped.names.isEmpty)
        XCTAssertEqual(allSkipped.skip, ["room-1","room-2"])
    }
}

extension FamiliarVoicesTests {
    func testPooledRecognitionRequiresSupportAndAbstainsWithoutOwner() throws {
        let meeting = UUID(), revision = UUID()
        nonisolated func vector(_ index: Int, _ length: Int) -> [Float] {
            var v = [Float](repeating:0, count:length)
            v[index] = 1
            return v
        }
        func person(_ index: Int) -> LocalVoiceprintProfile {
            let source = VoiceSampleSource(meetingID: UUID(), track: .master, start: 0, end: 6)
            let row = VoiceSampleRecord(id: UUID(), source: source, learned: .now, seconds: 6,
                                        verifierID: VoiceprintEmbedding.verifierID, verification: vector(index,192))
            return .init(id: UUID(), name: "参考\(index)", modelID: VoiceprintEmbedding.currentModelID,
                         embedding: vector(index,256), speechSeconds: 6, createdAt: .now, records: [row])
        }
        let known = person(0), other = person(1)
        let clips = [turn(0),turn(7),turn(14),turn(21)]
        func trials(_ profiles: [LocalVoiceprintProfile], conflicting: Bool = false) throws -> [VoiceTrial] {
            try clips.enumerated().map { i, clip in
                let speaker = i == 0 && conflicting ? 1 : 0
                func sample(_ length: Int, _ strength: Float) -> [Float] {
                    var v = vector(speaker,length)
                    v[speaker] = strength
                    v[2] = 0.5
                    v[i+3] = sqrt(1 - strength * strength - 0.25)
                    return v
                }
                let a = sample(256, 0.48), b = sample(192, 0.66)
                let scores = try profiles.map { try VoiceEvidenceScore(profile:$0,primary:a,verification:b) }
                let direct = LocalVoiceprintLibrary.directMatch(candidates:profiles,scores:scores,token:revision)
                let observation = VoiceObservation(revision:revision, direct:direct, scores:scores,
                    primary:a,secondary:b,repeated:[],speechSeconds:5)
                return VoiceTrial(id:clip.id,group:"room-1",source:.init(meetingID:meeting,track:.master,
                    start:clip.startTime,end:clip.endTime),observation:observation)
            }
        }
        let both = [known,other]
        let votes = try trials(both)
        let result = try XCTUnwrap(PreparedVoice.pooled(clips,trials:votes,profiles:both))
        XCTAssertEqual(result.suggestion.profileID, known.id)
        XCTAssertTrue(result.automatic)
        XCTAssertNil(try PreparedVoice.pooled(clips,trials:trials([other]),profiles:[other]))
        XCTAssertNil(try PreparedVoice.pooled(clips,trials:trials(both,conflicting:true),profiles:both))
        XCTAssertNil(try PreparedVoice.pooled(clips,trials:[votes[0],votes[0]],profiles:both))
        XCTAssertNil(try PreparedVoice.pooled(clips,trials:[votes[0]],profiles:both))
        let pair = try XCTUnwrap(PreparedVoice.pooled(clips,trials:Array(votes.prefix(2)),profiles:both))
        XCTAssertFalse(pair.automatic)
    }
}

private struct RosterTestExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        .init(values: .init(repeating: 1, count: 256), speechSeconds: 5,
              verification: .init(repeating: 1, count: 192))
    }

    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? {
        .init(values: .init(repeating: 1, count: 256), speechSeconds: Double(samples.count) / 16_000)
    }
}

extension FamiliarVoicesTests {
    private func entry(_ id: String, _ start: Double, _ duration: Double) -> CanonicalTranscriptEntry {
        .init(id: UUID(), transcriptIDs: [UUID()], startTime: start, endTime: start + duration, text: "发言",
              speakerID: id, source: .room, isManuallyEdited: false, attributionStatus: .attributed)
    }

    func testShortSelectionIsBoundedAndNeverAvailableForEnrollmentOrBlindReview() throws {
        var echo = entry("a", 15, 4)
        echo.sourceEvidence = .possibleEcho
        let unsafe = entry("a", 21, 3)
        var edited = entry("a", 26, 3)
        edited.attributionStatus = .manuallyAssigned
        let clips = [entry("a", 0, 0.99), entry("a", 2, 1), entry("a", 4, 4.99), entry("a", 10, 5),
                     echo, unsafe, edited, entry("a", 32, 3), entry("b", 33, 4)]
        let groups = VoiceGroup.make(clips, excluding: Set(unsafe.transcriptIDs))
        let group = try XCTUnwrap(groups.first(where: { $0.id == "a" }))
        XCTAssertEqual(group.shortWindows.map(\.startTime), [4,2])
        XCTAssertEqual(group.windows.map(\.startTime), [10])
        XCTAssertEqual(group.reviewWindows.count, 1)
        XCTAssertEqual(group.groupingWindows.count, 3)
        XCTAssertEqual(groups.last?.groupingWindows.count, 0)
        let phrases = (0..<12).map { entry("r", Double($0 * 4), 2) }
        XCTAssertEqual(VoiceGroup.make(phrases).first?.groupingWindows.count, 4)
        let long = (0..<3).map { entry("r", 50 + Double($0 * 7), 6) }
        XCTAssertEqual(VoiceGroup.make(phrases + long).first?.groupingWindows.count, 3)
    }

    func testShortSpeechGroupsAndSuggestsWithoutAutosaveOrTraining() async throws {
        let store = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: store, extractor: RosterTestExtractor(), enabled: true)
        try await library.enroll(name: "许", samples: audio, consent: true,
                                 source: .init(meetingID: UUID(), track: .master, start: 0, end: 5))
        let groups = VoiceGroup.make([entry("a",0,3),entry("b",4,3),entry("a",8,3),entry("b",12,3),
                                      entry("c",16,3),entry("d",20,3),entry("e",24,3)])
        var pcm = Array(repeating: Float(0.05), count: 28 * 16_000)
        for i in 8 * 16_000..<16 * 16_000 { pcm[i] = 0.06 }
        let fake = VoiceprintTestReader([.init(samples: pcm, startingAt: 0)])
        let reader = VoiceprintClipReader(reader: fake)
        let pass = try await reader.prepareRoster(meetingID: UUID(), groups: groups,
            tracks: [.master: groups.flatMap(\.groupingWindows)], library: library)
        XCTAssertFalse(pass.partial)
        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(pass.matches.values.allSatisfy { !$0.automatic })
        let form = VoiceRosterDraft(groups: groups, names: [:], matches: pass.matches, skipped: ["e"],
                                    revision: 1, libraryRevision: nil, options: [])
        let rows = form.rows()
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.suggestedName, "许")
        XCTAssertNil(rows.last?.suggestedName)
        XCTAssertEqual(rows.last?.groups.count, 2)
        XCTAssertTrue(form.changes(split: [], edits: [:], ignored: []).names.isEmpty)
        XCTAssertEqual(form.changes(split: [], edits: ["a":"许"], ignored: ["c"]).names, ["a":"许","b":"许"])
        XCTAssertEqual(form.changes(split: [], edits: [:], ignored: ["c"]).skip, ["c","d"])
        XCTAssertEqual(form.changes(split: ["a","b"], edits: ["a":"唐"], ignored: []).names, ["a":"唐"])
        XCTAssertEqual(store.state.withLock { $0.saves }, 1)
    }

    func testSameFullNameCompetesOnceAfterMeetingExclusionAndDoesNotChangeStorage() async throws {
        let store = VoiceprintTestStore()
        let meeting = UUID(), other = UUID()
        func reference(_ name: String, _ source: UUID, _ start: Double) -> LocalVoiceprintProfile {
            let record = VoiceSampleRecord(id: UUID(), source: .init(meetingID: source, track: .master, start: start, end: start+5),
                learned: .now, seconds: 5, verifierID: nil, verification: nil)
            return .init(id: UUID(), name: name, modelID: VoiceprintEmbedding.currentModelID,
                         embedding: Array(repeating: 1,count: 256), speechSeconds: 5, createdAt: .now, records: [record])
        }
        let a = reference("许",meeting,0), b = reference("许",other,1), c = reference(" 许 ",other,9)
        let people = LocalVoiceprintLibrary.byFullName([a,b,c,reference("许明",other,16)].compactMap { $0.outside(meeting) })
        XCTAssertEqual(people.map(\.name), ["许", "许明"])
        XCTAssertEqual(people[0].vectors.count, 2)
        XCTAssertEqual(people[0].records?.count, 2)
        try store.save([a,b,c])
        let library = LocalVoiceprintLibrary(store: store, extractor: VoiceprintTestExtractor(), enabled: true)
        let found = try await library.observe(samples: audio, excludingMeeting: meeting)
        XCTAssertEqual(found?.direct?.profileID, b.id)
        XCTAssertEqual(found?.scores.count, 1)
        XCTAssertEqual(store.load().map(\.id), [a.id,b.id,c.id])
        XCTAssertEqual(store.load().first?.vectors.count, 1)
    }
}

extension FamiliarVoicesTests {
    func testShortGroupingRejectsRivalsOverlapCrossTrackAndTransitiveLinks() throws {
        let meeting = UUID(), revision = UUID()
        let groups = VoiceGroup.make([entry("a",0,3), entry("b",4,3), entry("c",8,3)])
        func vector(_ angle: Double) -> [Float] {
            [Float(cos(angle)), Float(sin(angle))] + Array(repeating: 0, count: 254)
        }
        func person(_ name: String, _ angle: Double) -> LocalVoiceprintProfile {
            .init(id: UUID(), name: name, modelID: VoiceprintEmbedding.currentModelID, embedding: vector(angle),
                  speechSeconds: 6, createdAt: .now)
        }
        let owner = person("甲",0), near = person("乙",0.02)
        func sample(_ i: Int, angle: Double = 0, peer: LocalVoiceprintProfile? = nil,
                    track: AudioTrack = .master, start: Double? = nil, token: UUID? = nil) throws -> VoiceTrial {
            let clip = groups[i].first
            let primary = vector(angle)
            let scores = try [owner, peer].compactMap { $0 }.map {
                try VoiceEvidenceScore(profile: $0, primary: primary, verification: nil)
            }
            let observation = VoiceObservation(revision: token ?? revision, direct: nil, scores: scores, primary: primary,
                                               secondary: nil, repeated: [], speechSeconds: 3)
            return .init(id: clip.id, group: groups[i].id, source: .init(meetingID: meeting, track: track,
                         start: start ?? clip.startTime, end: (start ?? clip.startTime) + 3), observation: observation)
        }
        func result(_ trials: [VoiceTrial]) -> [String:PreparedVoice] {
            MeetingVoiceAnalysis.analyze(groups: groups, trials: trials, matches: [:], pooled: [:])
        }
        XCTAssertTrue(try result([sample(0)]).isEmpty)
        XCTAssertTrue(try result([sample(0),sample(1,peer:near)]).isEmpty)
        XCTAssertTrue(try result([sample(0),sample(1,track:.system)]).isEmpty)
        XCTAssertTrue(try result([sample(0),sample(1,start:1)]).isEmpty)
        XCTAssertTrue(try result([sample(0),sample(1,token:UUID())]).isEmpty)
        let linked = try result([sample(0,angle: -0.6),sample(1),sample(2,angle:0.6)])
        XCTAssertEqual(Set(linked.keys), ["a","b"])
        XCTAssertTrue(linked.values.allSatisfy { $0.groupOnly && !$0.automatic && $0.visibleName == nil })
    }

    func testShortMatchesCannotPromoteOneLongVoteToAutomaticName() async throws {
        let store = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: store, extractor: RosterTestExtractor(), enabled: true)
        try await library.enroll(name: "甲", samples: audio, consent: true,
                                 source: .init(meetingID: UUID(), track: .master, start: 0, end: 5))
        let groups = VoiceGroup.make([entry("a",0,5),entry("b",6,3),entry("a",10,3),entry("a",14,3)])
        let fake = VoiceprintTestReader([.init(samples: .init(repeating: 0.05,count: 18 * 16_000), startingAt: 0)])
        let reader = VoiceprintClipReader(reader: fake)
        let pass = try await reader.prepareRoster(meetingID: UUID(), groups: groups,
            tracks: [.master: groups.flatMap(\.groupingWindows)], library: library)
        XCTAssertFalse(pass.partial)
        XCTAssertEqual(pass.matches["a"]?.visibleName, "甲")
        XCTAssertEqual(pass.matches["a"]?.automatic, false)
        XCTAssertNil(pass.matches["b"]?.visibleName)
        XCTAssertEqual(store.state.withLock { $0.saves }, 1)
    }
}

private struct PhraseTestExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        .init(values: [1,0] + .init(repeating: 0, count: 254), speechSeconds: Double(samples.count)/16_000,
              verification: .init(repeating: 1, count: 192))
    }
    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? {
        let sign: Float = samples.first! > 0.15 ? -1 : 1
        return .init(values: [0.25,sign] + .init(repeating: 0, count: 254), speechSeconds: Double(samples.count)/16_000)
    }
}

extension FamiliarVoicesTests {
    func testJointRecheckRequiresDistinctConsistentShortPhrasesAndOnlyOffersReplay() async throws {
        let store = VoiceprintTestStore()
        let library = LocalVoiceprintLibrary(store: store, extractor: PhraseTestExtractor(), enabled: true)
        try await library.enroll(name: "甲", samples: audio, consent: true,
                                 source: .init(meetingID: UUID(), track: .master, start: 0, end: 5))
        func check(_ amplitudes: [Float]) async throws -> PreparedVoice? {
            let turns = amplitudes.indices.map { entry("one", Double($0 * 4), 2) }
            let chunks = amplitudes.enumerated().map { index, level in
                MeetingAudioSampleChunk(samples: Array(repeating: level, count: 32000), startingAt: Double(index * 4))
            }
            let groups = VoiceGroup.make(turns)
            let reader = VoiceprintClipReader(reader: VoiceprintTestReader(chunks))
            let result = try await reader.prepareRoster(meetingID: UUID(), groups: groups,
                tracks: [.master: groups.flatMap(\.groupingWindows)], library: library)
            XCTAssertFalse(result.partial)
            return result.matches["one"]
        }
        let good = try await check([0.04,0.06,0.09])
        XCTAssertEqual(good?.visibleName, "甲")
        XCTAssertEqual(good?.automatic, false)
        XCTAssertEqual(good?.suggestion.needsListening, true)
        XCTAssertEqual(good?.clip.endTime, 2)
        let repeated = try await check([0.04,0.04,0.04])
        let mixed = try await check([0.04,0.06,0.09,0.18])
        let tooShort = try await check([0.04,0.06])
        XCTAssertNil(repeated)
        XCTAssertNil(mixed)
        XCTAssertNil(tooShort)
        XCTAssertEqual(store.state.withLock { $0.saves }, 1)
    }
}

extension FamiliarVoicesTests {
    func testRisingRivalAtEdgeVetoesShortSuggestionEvenWhenLeaderNeverChanges() {
        let target = UUID(), rival = UUID()
        func window(_ leader: Float, _ other: Float) -> [VoiceEvidenceScore] {
            [.init(id: target, primary: 0.71, secondary: leader), .init(id: rival, primary: 0.42, secondary: other)]
        }
        XCTAssertTrue(MeetingVoiceAnalysis.stableVerifier(profile: target, windows: [window(0.87,0.50), window(0.86,0.56)]))
        XCTAssertFalse(MeetingVoiceAnalysis.stableVerifier(profile: target, windows: [window(0.90,0.53), window(0.88,0.67)]))
        XCTAssertFalse(MeetingVoiceAnalysis.stableVerifier(profile: target, windows: [window(0.90,0.60), window(0.79,0.67)]))
        XCTAssertFalse(MeetingVoiceAnalysis.stableVerifier(profile: target, windows: []))
    }
}
