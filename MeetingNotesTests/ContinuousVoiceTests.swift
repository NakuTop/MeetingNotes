import XCTest
@testable import MeetingNotes

final class ContinuousVoiceTests: XCTestCase {
    func testScanKeepsOneVotePerInterval() {
        var cut = ContinuousVoiceScan.Segmenter()
        let mask = [Int](repeating:1,count:600)
        let region = ContinuousVoiceScan.Region(group:"1",source:.room,begin:0,end:18*Scan.rate)
        cut.add(mask,region:region,start:0,length:Scan.block,final:false)
        cut.add(mask,region:region,start:Scan.advance,length:Scan.block,final:true)
        XCTAssertEqual(cut.covered,region.end)
        XCTAssertEqual(cut.validCount,cut.windowCount)
        let spans = cut.verificationRegions()
        XCTAssertEqual(spans.count,2)
        XCTAssertEqual(spans.first?.end,spans.last?.begin)
    }
}

extension ContinuousVoiceTests {
    typealias Scan = ContinuousVoiceScan

    private func e(_ a: Double, _ b: Double, _ group: String = "one",
                   _ source: TranscriptAudioSource = .room) -> CanonicalTranscriptEntry {
        .init(id:UUID(), transcriptIDs:[UUID()], startTime:a, endTime:b,text:"原话",speakerID:group,
              source:source,isManuallyEdited:false,attributionStatus:.attributed)
    }

    private func v(_ axis:Int, _ count:Int = 192) -> [Float] {
        var values = [Float](repeating:0,count:count)
        values[axis] = 1
        return values
    }

    func testContinuousTimelineIncludesSpeechBeyondThePriorShortlist() throws {
        let rows = (0..<40).map { e(Double($0*10),Double($0*10+9)) }
        let groups = VoiceGroup.make(rows,preserveAll:true)
        XCTAssertEqual(groups.first?.groupingWindows.count,13)
        let timeline = Scan.regions(entries:rows,excluding:[],groups:groups) { _ in .master }
        XCTAssertEqual(timeline[.master]?.count,40)
        XCTAssertEqual(timeline[.master]?.last?.end,399*16000)
    }

    func testRegionFencesIncludeOtherTracksAndVeryShortSkippedInterjections() {
        let rows = [e(0,3),e(3,3.1,"two",.system),e(3.1,6),e(6.15,7),e(7,7.1),e(7.1,9)]
        let groups = VoiceGroup.make(rows,preserveAll:true)
        let timeline = Scan.regions(entries:rows,excluding:Set(rows[4].transcriptIDs),groups:groups) {
            $0 == .system ? .system : .master
        }
        XCTAssertEqual(timeline[.master]?.map(\.end),[48000,112000,144000])
        XCTAssertEqual(timeline[.master]?[1].sentences.count,2)
    }

    func testOverlapManualEchoAndUncertainAreExcluded() {
        var rows = [e(0,4),e(3,6),e(7,13),e(14,20),e(22,30),e(31,38)]
        rows[2].attributionStatus = .manuallyAssigned
        rows[3].sourceEvidence = .possibleEcho
        rows[4].attributionStatus = .uncertain
        let groups = VoiceGroup.make(rows,preserveAll:true)
        let timeline = Scan.regions(entries:rows,excluding:[],groups:groups) { _ in .master }
        XCTAssertEqual(timeline[.master]?.map(\.begin),[31*16000])
    }

    func testNoStitchingAcrossMissingAudioOrAnotherSpeaker() throws {
        let regions = [Scan.Region(group:"one",source:.room,begin:0,end:96000),
                       Scan.Region(group:"two",source:.room,begin:96000,end:144000)]
        var cursor = Scan.Cursor()
        func take(_ start:Double, _ count:Int, _ signal:Float) throws -> [(Int,Int,[Float])] {
            try cursor.take(.init(samples:Array(repeating:signal,count:count),startingAt:start),
                            regions:regions,width:48000,hop:24000)
        }
        XCTAssertTrue(try take(0,32000,0.1).isEmpty)
        let rest = try take(3,48000,0.2)
        XCTAssertEqual(rest.map { $0.1 },[48000])
        XCTAssertTrue(rest[0].2.allSatisfy { $0 == 0.2 })
        let next = try take(6,48000,0.3)
        XCTAssertEqual(next.map { $0.1 },[96000])
        XCTAssertTrue(next[0].2.allSatisfy { $0 == 0.3 })
        XCTAssertThrowsError(try take(.nan,1,0))
    }

    func testSpeakerChangeAndRejectedWindowInterruptContinuousSpeech() {
        let region = Scan.Region(group:"one",source:.room,begin:0,end:16*Scan.rate)
        var cut = Scan.Segmenter()
        let mask = [Int](repeating:1,count:180) + [Int](repeating:2,count:180) +
                   [Int](repeating:4,count:90) + [Int](repeating:3,count:150)
        cut.add(mask,region:region,start:0,length:Scan.block,final:true)
        XCTAssertLessThan(cut.validCount,cut.windowCount)
        XCTAssertEqual(cut.spans.count,3)
        XCTAssertLessThanOrEqual(cut.spans[0].end,cut.spans[1].begin)
        XCTAssertLessThan(cut.spans[1].end,cut.spans[2].begin)
        XCTAssertTrue(cut.verificationRegions().allSatisfy { $0.end-$0.begin >= 5*Scan.rate })
    }

    func testDistributedCapKeepsLateSpeech() throws {
        var cut = Scan.Segmenter()
        let region = Scan.Region(group:"one",source:.room,begin:0,end:1200*Scan.rate)
        for i in 0..<150 {
            cut.add([Int](repeating:1,count:600),region:region,start:i*Scan.advance,
                    length:i == 149 ? Scan.advance : Scan.block,final:i == 149)
        }
        XCTAssertEqual(cut.covered,region.end)
        let samples = cut.verificationRegions()
        XCTAssertEqual(samples.count,20)
        XCTAssertGreaterThan(try XCTUnwrap(samples.last).begin,1100*Scan.rate)
        XCTAssertTrue(zip(samples,samples.dropFirst()).allSatisfy { $0.end <= $1.begin })
    }

    private func sample(_ index:Int, _ axis:Int = 0, group:String = "one") -> Scan.Sample {
        let id = UUID()
        return .init(group:group,source:.room,frames:(index*96000)..<((index+1)*96000),
              primary:v(axis,256),secondary:v(axis),transcriptIDs:[id],replay:[id:Double(index*6)..<Double(index*6+1)])
    }

    func testIndependentPairsCannotReuseOneWindowOrCrossDifferentVoices() {
        let left = [sample(0),sample(1)]
        XCTAssertFalse(ContinuousVoiceDecision.linked(left,[sample(3),sample(4,1)]))
        XCTAssertFalse(ContinuousVoiceDecision.linked(left,[sample(3),sample(3)]))
        XCTAssertTrue(ContinuousVoiceDecision.linked(left,[sample(3),sample(4)]))
    }

    private func resolve(_ samples: [Scan.Sample], duplicateReference: Bool = false, local: Bool = false,
                         stale: Bool = false, hidden: Bool = false) throws -> PreparedVoice {
        let meeting = UUID(), other = UUID(), revision = UUID()
        let group = try XCTUnwrap(VoiceGroup.make([e(0,9)]).first)
        let window = try XCTUnwrap(group.windows.first)
        let profiles = [0,1].map { axis in
            let records = [0.0,10.0].map { offset in
                let t = duplicateReference ? 0 : offset
                return VoiceSampleRecord(id:UUID(),source:.init(meetingID:local ? meeting : other,
                    track:.master,start:t,end:t+6),learned:.now,seconds:6,verifierID:VoiceprintEmbedding.verifierID,
                    verification:v(axis))
            }
            return LocalVoiceprintProfile(id:UUID(),name:"人\(axis)",modelID:VoiceprintEmbedding.currentModelID,
                embedding:v(axis,256),speechSeconds:6,createdAt:.now,records:records,additionalEmbeddings:[v(axis,256)])
        }
        let match = VoiceprintSuggestion(profileID:profiles[0].id,name:profiles[0].name,similarity:0.6,
                                          revision:revision,verificationSimilarity:0.72,needsListening:true)
        var prior = PreparedVoice(suggestion:match,automatic:false,clip:window)
        if hidden { prior.groupOnly = true; prior.reviewCluster = UUID(); prior.linkedSamples = [window.id] }
        let t = VoiceTrial(id:window.id,group:group.id,source:.init(meetingID:meeting,track:.master,start:0,end:9),
            observation:.init(revision:revision,direct:match,scores:[],primary:v(0,256),secondary:v(0),
                              repeated:[profiles[0].id],speechSeconds:8))
        let scan = Scan(key:t.source.meetingKey,track:.master,revision:stale ? UUID() : revision,samples:samples)
        let result = ContinuousVoiceDecision.resolve([group.id:prior],scans:[scan],groups:[group],
                                                      trials:[t],profiles:profiles)
        return try XCTUnwrap(result[group.id])
    }

    func testOnlyRepeatedConsistentExternalEvidenceCanPromoteSuggestion() throws {
        let three = [sample(0),sample(1),sample(2)]
        XCTAssertTrue(try resolve(three).automatic)
        XCTAssertFalse(try resolve(three,stale:true).automatic)
        XCTAssertFalse(try resolve(three,local:true).automatic)
        XCTAssertFalse(try resolve(three,duplicateReference:true).automatic)
        XCTAssertFalse(try resolve(three + [sample(3,1)]).automatic)
        XCTAssertFalse(try resolve(three + [sample(2)]).automatic)
        XCTAssertFalse(try resolve([sample(0),sample(1)]).automatic)
    }

    func testVerificationScopePreservesShortOnlySpeakersAndExistingAnchors() throws {
        let groups = VoiceGroup.make([e(0,7,"a"),e(9,16,"b"),e(17,20,"c"),e(21,24,"c")])
        let clip = try XCTUnwrap(groups.first { $0.id == "a" }?.first)
        let hint = VoiceprintSuggestion(profileID:UUID(),name:"甲",similarity:0.9,revision:UUID())
        let prior = ["a":PreparedVoice(suggestion:hint,automatic:true,clip:clip)]
        let trial = VoiceTrial(id:UUID(),group:"c",source:.init(meetingID:UUID(),track:.master,start:17,end:20),
            observation:.init(revision:hint.revision,direct:nil,scores:[],primary:v(0,256),secondary:nil,repeated:[]))
        XCTAssertNil(Scan.Scope(matches:[:],groups:groups,trials:[trial]))
        XCTAssertNil(Scan.Scope(matches:prior,groups:groups,trials:[]))
        let scope = try XCTUnwrap(Scan.Scope(matches:prior,groups:groups,trials:[trial]))
        let selected: [Scan.Region] = [
            .init(group:"a",source:.room,begin:0,end:7*Scan.rate),
            .init(group:"b",source:.room,begin:9*Scan.rate,end:16*Scan.rate),
            .init(group:"c",source:.room,begin:17*Scan.rate,end:20*Scan.rate),
            .init(group:"c",source:.room,begin:21*Scan.rate,end:24*Scan.rate)
        ]
        XCTAssertEqual(scope.verificationRegions(selected).map(\.group),["a","c","c"])
        XCTAssertEqual(scope.verificationRegions(Array(selected.dropLast())).map(\.group),["a"])
    }

    func testLocalizedHintRequiresWholeDisplayTurnAndDoesNotFillMixedRow() throws {
        let a = sample(0), b = sample(1), other = sample(2,1)
        let match = try resolve([a,b,other],hidden:true)
        XCTAssertEqual(match.located,a.transcriptIDs.union(b.transcriptIDs))
        XCTAssertNil(match.visibleName)
        XCTAssertFalse(match.automatic)
        func hint(_ items:Set<UUID>,_ status:SpeakerAttributionStatus) -> String? {
            let turn = TranscriptDisplayTurn(canonicalEntryID:UUID(),correctionID:nil,transcriptIDs:Array(items),
                startTime:0,endTime:2,text:"原话",speakerID:"one",source:.room,isHighlighted:false,attributionStatus:status)
            return TranscriptSpeakerDisplayPolicy.localizedHint(for:turn,match:match)
        }
        XCTAssertEqual(hint(a.transcriptIDs,.attributed),"人0")
        XCTAssertNil(hint(a.transcriptIDs.union(other.transcriptIDs),.attributed))
        XCTAssertNil(hint(a.transcriptIDs,.manuallyAssigned))
        XCTAssertNil(hint(a.transcriptIDs,.overlapping))
    }
}

extension ContinuousVoiceTests {
    func testReviewOnlyShortsNeedHistoryAndEverySameMeetingPeer() throws {
        let meeting = UUID(), revision = UUID(), id = UUID()
        let refs = [0.0,8.0].map { t in
            VoiceSampleRecord(id:UUID(),source:.init(meetingID:UUID(),track:.master,start:t,end:t+6),
                learned:.now,seconds:6,verifierID:VoiceprintEmbedding.verifierID,verification:v(0))
        }
        let profile = LocalVoiceprintProfile(id:id,name:"甲",modelID:VoiceprintEmbedding.currentModelID,
            embedding:v(0,256),speechSeconds:6,createdAt:.now,records:refs,additionalEmbeddings:[v(0,256)])
        let hint = VoiceprintSuggestion(profileID:id,name:"甲",similarity:0.8,revision:revision,verificationSimilarity:0.9)
        let rows = [e(0,7,"a"),e(10,17,"b"),e(20,27,"c"),e(30,33,"d"),e(35,38,"d")]
        let groups = VoiceGroup.make(rows,preserveAll:true)
        let pending = UUID()
        var previous = [String:PreparedVoice]()
        var trials = [VoiceTrial]()
        for g in groups {
            let short = g.id == "d", clip = g.first
            if !short {
                previous[g.id] = PreparedVoice(suggestion:hint,automatic:g.id=="a",clip:clip,
                    reviewCluster:g.id=="a" ? nil : pending,groupOnly:g.id != "a",linkedSamples:[clip.id])
            }
            let source = VoiceSampleSource(meetingID:meeting,track:.master,start:clip.startTime,end:clip.endTime)
            trials.append(.init(id:clip.id,group:g.id,source:source,observation:.init(revision:revision,
                direct:short ? nil : hint,scores:[],primary:v(0,256),secondary:short ? nil : v(0),
                repeated:[id],speechSeconds:short ? 3 : 6)))
        }
        var scan = Scan(key:trials[0].source.meetingKey,track:.master,revision:revision)
        scan.phrases = [30,35].map { t in
            Scan.Sample(group:"d",source:.room,frames:t*16000..<(t+3)*16000,primary:v(0,256),secondary:v(0))
        }
        func evaluate(_ input:[VoiceTrial]) -> [String:PreparedVoice] {
            ContinuousVoiceDecision.resolve(previous,scans:[scan],groups:groups,trials:input,profiles:[profile])
        }
        let updated = evaluate(trials)
        let added = try XCTUnwrap(updated["d"])
        XCTAssertTrue(added.groupOnly)
        XCTAssertEqual(added.reviewCluster,pending)
        XCTAssertFalse(added.automatic)
        XCTAssertNil(added.visibleName)
        let draft = VoiceRosterDraft(groups:groups,names:[:],matches:updated,skipped:[],
                                     revision:1,libraryRevision:revision,options:[])
        XCTAssertEqual(draft.changes(split:[],edits:[:],ignored:[]).names,["a":"甲"])
        XCTAssertEqual(draft.rows().count,2)
        XCTAssertNil(evaluate(trials.filter { $0.group != "b" })["d"]?.reviewCluster)
        scan.phrases.removeLast()
        XCTAssertNil(evaluate(trials)["d"])
    }
}
