import Foundation
import XCTest
@testable import MeetingNotes

final class MeetingVoiceFragmentTests: XCTestCase {
    private let meeting = UUID(), token = UUID()
    private typealias Input = (group:VoiceGroup, trials:[VoiceTrial])
    private struct Utterance {
        let axis: Int
        let p: Float
        let v: Float
        let room: Int
        init(_ axis: Int, _ p: Float = 0.60, _ v: Float = 0.76, room: Int = 8) {
            self.axis = axis
            self.p = p
            self.v = v
            self.room = room
        }
        func vector(_ size: Int, _ weight: Float) -> [Float] {
            var values = [Float](repeating:0,count:size)
            values[axis] = weight
            values[room] = sqrt(1 - weight * weight)
            return values
        }
    }

    private func profile(_ axis: Int, from: UUID? = nil) -> LocalVoiceprintProfile {
        let base = Utterance(axis)
        let records = [0,10].map { t in
            VoiceSampleRecord(id:UUID(), source:.init(meetingID:from ?? UUID(), track:.master,
                start:Double(t), end:Double(t+7)), learned:.now, seconds:7,
                verifierID:VoiceprintEmbedding.verifierID, verification:base.vector(192,1))
        }
        return .init(id:UUID(), name:"人员\(axis)", modelID:VoiceprintEmbedding.currentModelID,
                     embedding:base.vector(256,1), speechSeconds:7, createdAt:.now, records:records,
                     additionalEmbeddings:[base.vector(256,1)])
    }

    private func input(_ id: String, _ sounds: [Utterance], _ people: [LocalVoiceprintProfile],
                       start: Int = 0, track: AudioTrack = .master) throws -> Input {
        var rows = [CanonicalTranscriptEntry](), trials = [VoiceTrial]()
        for (index, sound) in sounds.enumerated() {
            let t = Double(start + 10*index), key = UUID()
            rows.append(.init(id:UUID(), transcriptIDs:[key], startTime:t, endTime:t+7, text:"发言",
                speakerID:id, source:.room, isManuallyEdited:false, attributionStatus:.attributed))
            let a = sound.vector(256,sound.p), b = sound.vector(192,sound.v)
            let scores = try people.map { try VoiceEvidenceScore(profile:$0,primary:a,verification:b) }
            let vote = LocalVoiceprintLibrary.directMatch(candidates:people,scores:scores,token:token)
            let observed = VoiceObservation(revision:token,direct:vote,scores:scores,
                primary:a,secondary:b,repeated:Set(people.map(\.id)),speechSeconds:6)
            trials.append(.init(id:key,group:id,source:.init(meetingID:meeting,track:track,start:t,end:t+7),
                                observation:observed))
        }
        return (try XCTUnwrap(VoiceGroup.make(rows,preserveAll:true).first),trials)
    }

    private func resolve(_ items: [Input], _ people: [LocalVoiceprintProfile]) -> [String:PreparedVoice] {
        let all = items.flatMap(\.trials)
        var votes = [UUID:VoiceprintSuggestion]()
        for t in all { votes[t.id] = t.observation.direct }
        return MeetingVoiceAnalysis.analyze(groups:items.map(\.group), trials:all, matches:votes, pooled:[:], profiles:people)
    }

    func testMatchingReassignsFirstChoiceInsteadOfCountingAClipTwice() {
        XCTAssertEqual(MeetingVoiceFragments.independentPairs([[0,1],[0],[2]],rightCount:3),3)
        XCTAssertEqual(MeetingVoiceFragments.independentPairs([[0],[0],[0]],rightCount:3),1)
        XCTAssertEqual(MeetingVoiceFragments.independentPairs([[0,1,2]],rightCount:3),1)
        XCTAssertEqual(MeetingVoiceFragments.independentPairs([[-1,4]],rightCount:1),0)
    }

    func testCrossIDReclusteringKeepsAnonymousRowsReversibleAndPrioritizesBothSides() throws {
        let people = [profile(2)]
        let a = try input("a", [Utterance(3,room:15)] + Array(repeating:Utterance(0), count:3), people)
        let b = try input("b", Array(repeating:Utterance(0,room:9), count:3), people, start:60)
        let matches = resolve([a,b],people)
        XCTAssertEqual(matches.count,2)
        let form = VoiceRosterDraft(groups:[a.group,b.group],names:[:],matches:matches,skipped:[],
                                    revision:1,libraryRevision:token,options:[])
        XCTAssertEqual(form.rows().count,1)
        let row = try XCTUnwrap(form.rows().first)
        XCTAssertNil(row.suggestedName)
        XCTAssertEqual(row.clips.prefix(2).compactMap(\.speakerID),["a","b"])
        XCTAssertNotEqual(row.clips.first?.id,a.trials.first?.id)
        XCTAssertTrue(form.changes(split:[],edits:[:],ignored:[]).names.isEmpty)
        let split = form.rows(split:["a","b"])
        XCTAssertEqual(split.count,2)
        for item in split { XCTAssertTrue(item.clips.allSatisfy { $0.speakerID == item.id }) }
        XCTAssertEqual(form.changes(split:[],edits:[:],ignored:["a"]).skip,["a","b"])
        let reversed = resolve([(b.group,b.trials.reversed()),(a.group,a.trials.reversed())],people)
        XCTAssertNotNil(reversed["a"]?.reviewCluster)
        XCTAssertEqual(reversed["a"]?.reviewCluster,reversed["b"]?.reviewCluster)
    }

    func testConflictingLargeSubgroupsAndOverlapsDoNotMerge() throws {
        let people = [profile(2)]
        let sound = Array(repeating:Utterance(0),count:3)
        let mixed = try input("a",sound + Array(repeating:Utterance(3,room:15),count:2),people)
        let a = try input("a",sound,people)
        let peer = Array(repeating:Utterance(0,room:9),count:3)
        let b = try input("b",peer,people,start:70)
        XCTAssertTrue(resolve([mixed,b],people).isEmpty)
        XCTAssertTrue(resolve([a,try input("b",peer,people,start:4)],people).isEmpty)
        XCTAssertTrue(resolve([a,try input("b",peer,people,start:70,track:.system)],people).isEmpty)
        XCTAssertTrue(resolve([a,b,try input("c",Array(repeating:Utterance(0,room:10),count:3),
                                            people,start:150)],people).isEmpty)
    }

    func testAnonymousNearMissCannotBeGroupedOnWeakEdgesAlone() throws {
        let people = [profile(2)]
        let a = try input("a", [Utterance(3,room:15)] + Array(repeating:Utterance(0,0.60,0.74), count:3), people)
        let b = try input("b", Array(repeating:Utterance(0,0.60,0.74,room:9), count:3), people, start:60)
        XCTAssertTrue(resolve([a,b],people).isEmpty)
    }

    func testThreeIDsMustAllAgreeBeforeSharingAnAnonymousRow() throws {
        let people = [profile(2)]
        var rows = [Input]()
        for i in 0..<3 {
            let noise = Utterance(4+i,room:18+i)
            let stable = Utterance(0,0.82,0.86,room:10+i)
            rows.append(try input("room-\(i)",[noise,stable,stable,stable],people,start:50*i))
        }
        let results = resolve(rows,people)
        XCTAssertEqual(results.count,3)
        XCTAssertEqual(Set(results.values.compactMap(\.reviewCluster)).count,1)
        XCTAssertTrue(results.values.allSatisfy { $0.visibleName == nil && !$0.automatic })
    }

    func testTwoConsistentMinorityVotesVetoTheWholeIDName() throws {
        let people = [profile(0),profile(1)]
        let dominant = Array(repeating:Utterance(0,0.60,0.75),count:5)
        let minority = Array(repeating:Utterance(1,0.33,0.53,room:16),count:2)
        let mixed = try input("a",dominant + minority,people)
        XCTAssertTrue(mixed.trials.suffix(2).allSatisfy { $0.observation.direct == nil })
        XCTAssertNil(resolve([mixed],people)["a"])
        XCTAssertEqual(resolve([try input("a",dominant,people)],people)["a"]?.automatic,true)
    }

    func testSinglePeakCannotSubstituteForIndependentHistoricalEvidence() throws {
        let people = [profile(0),profile(1)]
        let hit = Utterance(0,0.51,0.67)
        let other = Utterance(1,0.55,0.70,room:16)
        let steady = Utterance(0,0.36,0.56)
        let weak = Utterance(0,0.16,0.30)
        let batch = try input("a",[hit,steady,steady,steady,Utterance(3,room:15)],people)
        XCTAssertEqual(resolve([batch],people)["a"]?.automatic,true)
        XCTAssertFalse(resolve([try input("a",[hit,weak,weak,weak],people)],people)["a"]?.automatic == true)
        XCTAssertNil(resolve([try input("a",[hit,steady,steady,steady,other],people)],people)["a"])
    }

    func testNoExtraLinksWhenReferenceIsFromThisMeetingOrTheUserHasLabeledTheID() throws {
        let people = [profile(2,from:meeting)]
        let a = try input("a",Array(repeating:Utterance(0),count:3),people)
        let b = try input("b",Array(repeating:Utterance(0,room:9),count:3),people,start:50)
        XCTAssertTrue(resolve([a,b],people).isEmpty)
        let external = [profile(2)]
        var named = try input("a",Array(repeating:Utterance(0),count:3),external)
        named.group.priorLabel = "人工标记"
        XCTAssertTrue(resolve([named,b],external).isEmpty)
    }

    func testFragmentLinksDoNotSpreadAnAutomaticNameToMixedIDs() throws {
        let people = [profile(0),profile(1)]
        let clear = Utterance(0,0.85,0.91)
        let other = Utterance(1,0.80,0.93,room:15)
        let a = try input("a",[clear,clear,clear],people)
        let b = try input("b",[other,clear,clear,other],people,start:40)
        let c = try input("c",[clear,other,other,clear],people,start:100)
        let result = resolve([a,b,c],people)
        let form = VoiceRosterDraft(groups:[a.group,b.group,c.group],names:[:],matches:result,skipped:[],
                                    revision:1,libraryRevision:token,options:[])
        XCTAssertEqual(form.rows().count,2)
        XCTAssertEqual(form.changes(split:[],edits:[:],ignored:[]).names,["a":"人员0"])
        let joined = try XCTUnwrap(form.rows().first { $0.groups.count == 2 })
        XCTAssertNil(joined.suggestedName)
        XCTAssertFalse(joined.automatic)
        XCTAssertEqual(joined.clips.prefix(4).compactMap(\.speakerID),["b","c","b","c"])
        XCTAssertEqual(joined.match?.linkedSamples.count,2)
        XCTAssertEqual(joined.match?.conflictingSamples.count,2)
        XCTAssertEqual(form.changes(split:[],edits:[:],ignored:["b"]).skip,["b","c"])
        XCTAssertEqual(form.rows(split:["b","c"]).count,3)
        XCTAssertTrue(form.rows(split:["b","c"]).allSatisfy { row in row.clips.allSatisfy { $0.speakerID == row.id } })
        XCTAssertTrue(resolve([b,c],people).isEmpty)
        let d = try input("d",[other,clear,other],people,start:150)
        XCTAssertNil(resolve([a,b,d],people)["d"]?.reviewCluster)
    }

    func testTwoIndependentHalvesCanVerifyAPooledCandidateWithoutFillingFromNothing() throws {
        let people = [profile(0),profile(1)]
        let voice = Utterance(0,0.365,0.57)
        let a = try input("a",Array(repeating:voice,count:6),people)
        XCTAssertTrue(a.trials.allSatisfy { $0.observation.direct == nil })
        let anchor = try XCTUnwrap(a.group.windows.first)
        let suggestion = VoiceprintSuggestion(profileID:people[0].id,name:"人员0",similarity:0.44,
            revision:token,verificationSimilarity:0.65,needsListening:true,groupSupported:true)
        let pooled = PreparedVoice(suggestion:suggestion,automatic:false,clip:anchor)
        let votes = MeetingVoiceAnalysis.analyze(groups:[a.group],trials:a.trials,matches:[:],
            pooled:["a":pooled],profiles:people)
        XCTAssertEqual(votes["a"]?.automatic,true)
        XCTAssertNil(resolve([a],people)["a"]?.visibleName)
    }
}
