import Foundation
import XCTest
@testable import MeetingNotes

final class MeetingVoicePolicyTests: XCTestCase {
    private let meeting = UUID(), revision = UUID()

    private func axis(_ count: Int, _ i: Int, _ strength: Float = 1, _ noise: Int = 20) -> [Float] {
        var v = [Float](repeating: 0, count: count)
        v[i] = strength
        v[noise] = sqrt(1 - strength * strength)
        return v
    }

    private func reference(_ speaker: Int, _ name: String, repeated: Bool = false) -> LocalVoiceprintProfile {
        let rows = (0..<(repeated ? 2 : 1)).map { _ in
            VoiceSampleRecord(id: UUID(), source: .init(meetingID: UUID(), track: .master, start: 0, end: 7),
                              learned: .now, seconds: 7, verifierID: VoiceprintEmbedding.verifierID,
                              verification: axis(192,speaker))
        }
        return LocalVoiceprintProfile(id: UUID(), name: name, modelID: VoiceprintEmbedding.currentModelID,
            embedding: axis(256,speaker), speechSeconds: 7, createdAt: .now, records: rows,
            additionalEmbeddings: repeated ? [axis(256,speaker)] : [])
    }

    private typealias Block = (group: VoiceGroup, trials: [VoiceTrial])
    private func block(_ id: String, _ profiles: [LocalVoiceprintProfile], start: Int = 0,
                       count: Int = 3, speaker: Int = 0, p: Float = 0.48, v: Float = 0.69,
                       environment: Int = 5, track: AudioTrack = .master, other: Int? = nil) throws -> Block {
        var entries = [CanonicalTranscriptEntry]()
        var trials = [VoiceTrial]()
        for i in 0..<count {
            let offset = Double(start+i*10), tid = UUID()
            entries.append(.init(id: UUID(), transcriptIDs: [tid], startTime: offset, endTime: offset+7,
                text: "会议", speakerID: id, source: .room, isManuallyEdited: false, attributionStatus: .attributed))
            let current = i == 0 ? (other ?? speaker) : speaker
            func phrase(_ dimension: Int, _ root: Float) -> [Float] {
                var vector = axis(dimension, current, root, 30+i)
                vector[environment] = vector[30+i] * 0.90
                vector[30+i] *= sqrt(0.19)
                return vector
            }
            let a = phrase(256,p), b = phrase(192,v)
            let scores = try profiles.map { try VoiceEvidenceScore(profile: $0, primary: a, verification: b) }
            let direct = LocalVoiceprintLibrary.directMatch(candidates: profiles, scores: scores, token: revision)
            let obs = VoiceObservation(revision: revision, direct: direct, scores: scores, primary: a,
                secondary: b, repeated: Set(profiles.filter { $0.vectors.count > 1 }.map(\.id)), speechSeconds: 6)
            trials.append(.init(id:tid, group:id, source:.init(meetingID:meeting,track:track,start:offset,end:offset+7),observation:obs))
        }
        return (try XCTUnwrap(VoiceGroup.make(entries).first), trials)
    }

    private func resolve(_ blocks: [Block], _ profiles: [LocalVoiceprintProfile]) -> [String:PreparedVoice] {
        let trials = blocks.flatMap(\.trials)
        var votes = [UUID:VoiceprintSuggestion]()
        for t in trials { votes[t.id] = t.observation.direct }
        return MeetingVoiceAnalysis.analyze(groups: blocks.map(\.group), trials: trials, matches: votes,
                                             pooled: [:], profiles: profiles)
    }

    func testStableIndependentSpeechIdentifiesButASingleMatchCannotAutoFill() throws {
        let people = [reference(0,"同事"),reference(1,"另一位")]
        let multiple = try block("a",people)
        let one = try block("a",people,count:1)
        XCTAssertEqual(resolve([multiple],people)["a"]?.automatic, true)
        XCTAssertNil(resolve([one],people)["a"]?.visibleName)
        let clear = try block("a",people,count:1,p:0.91,v:0.95)
        XCTAssertEqual(resolve([clear],people)["a"]?.automatic, false)
        let mixed = try block("a",people,count:6,other:1)
        XCTAssertNil(resolve([mixed],people)["a"])
    }

    func testUnknownCanBeOneReviewRowWithoutAnIdentityOrAutomaticSave() throws {
        let people = [reference(2,"陌生人的竞争项")]
        let a = try block("a",people), b = try block("b",people,start:40)
        let matches = resolve([a,b],people)
        let form = VoiceRosterDraft(groups:[a.group,b.group],names:[:],matches:matches,skipped:[],
                                    revision:1,libraryRevision:revision,options:[])
        XCTAssertEqual(form.rows().count, 1)
        XCTAssertNil(form.rows().first?.suggestedName)
        XCTAssertTrue(form.changes(split:[],edits:[:],ignored:[]).names.isEmpty)
        XCTAssertEqual(form.changes(split:[],edits:["a":"许"],ignored:[]).names,["a":"许","b":"许"])
        XCTAssertEqual(form.rows(split:["a","b"]).count,2)
        XCTAssertEqual(form.changes(split:[],edits:[:],ignored:["a"]).skip,["a","b"])
    }

    func testNoLinkAcrossChannelsTimesOrConflictingSpeakers() throws {
        let people = [reference(2,"其他")]
        let a = try block("a",people)
        for b in [try block("b",people,start:1), try block("b",people,start:40,track:.system),
                  try block("b",people,start:40,speaker:1,environment:8),
                  try block("b",people,start:40,count:1)] {
            XCTAssertTrue(resolve([a,b],people).isEmpty)
        }
        let distinct = [reference(0,"许"),reference(1,"林")]
        let groups = [try block("c",distinct),try block("d",distinct,start:40,speaker:1)]
        let result = resolve(groups,distinct)
        let rows = MeetingVoiceRow.make(groups:groups.map(\.group),names:[:],matches:result,skipped:[])
        XCTAssertEqual(rows.count,2)
        XCTAssertEqual(Set(rows.compactMap(\.suggestedName)),["许","林"])
    }

    func testTwoSeparatedGroupsCanAgreeWithoutTransferringAnUnrelatedName() throws {
        let people = [reference(0,"许"),reference(1,"林")]
        let left = try block("a",people,count:2)
        let right = try block("b",people,start:40,count:2)
        let one = resolve([left],people)
        XCTAssertEqual(one["a"]?.automatic,false)
        let pair = resolve([left,right],people)
        XCTAssertEqual(pair.count,2)
        XCTAssertTrue(pair.values.allSatisfy { $0.automatic && $0.visibleName == "许" })
        let different = try block("c",people,start:40,count:2,environment:8)
        XCTAssertFalse(resolve([left,different],people).values.contains { $0.automatic })
    }

    func testNearTiesAndEmptyHistoryCannotManufactureNames() throws {
        let people = [reference(0,"同事甲"),reference(0,"同事乙")]
        let a = try block("a",people), b = try block("b",people,start:50)
        XCTAssertTrue(resolve([a,b],people).isEmpty)
        XCTAssertTrue(resolve([try block("c",[])],[]).isEmpty)
    }

    func testStrongShortContradictionBlocksLongAutoMatch() throws {
        let people = [reference(0,"许",repeated:true),reference(1,"林")]
        var a = try block("a",people,count:2,p:0.60,v:0.79)
        XCTAssertEqual(resolve([a],people)["a"]?.automatic, true)
        let tid = UUID()
        let entry = CanonicalTranscriptEntry(id: UUID(), transcriptIDs: [tid], startTime: 22, endTime: 25,
            text: "短句", speakerID: "a", source: .room, isManuallyEdited: false, attributionStatus: .attributed)
        a.group.shortWindows = try XCTUnwrap(VoiceGroup.make([entry],preserveAll:true).first).shortWindows
        XCTAssertEqual(a.group.groupingWindows.count, 3)
        let vector = axis(256,1)
        let scores = try people.map { try VoiceEvidenceScore(profile: $0, primary: vector, verification: nil) }
        let obs = VoiceObservation(revision: revision, direct: nil, scores: scores, primary: vector,
            secondary: nil, repeated: [], speechSeconds: 3)
        a.trials.append(.init(id:tid, group:"a", source:.init(meetingID:meeting,track:.master,start:22,end:25),observation:obs))
        XCTAssertNil(resolve([a],people)["a"])
    }

    func testIndependentNamesCannotBypassCrossGroupChecks() throws {
        let people = [reference(0,"许"), reference(1,"林")]
        let a = try block("a",people)
        for b in [try block("b",people,start:40,track:.system),
                  try block("b",people,start:40,environment:8),
                  try block("b",people,start:2)] {
            XCTAssertEqual(resolve([b],people)["b"]?.automatic, true)
            let matches = resolve([a,b],people)
            let rows = MeetingVoiceRow.make(groups:[a.group,b.group],names:[:],matches:matches,skipped:[])
            XCTAssertEqual(rows.count,2)
            XCTAssertTrue(rows.allSatisfy { !$0.automatic && $0.suggestedName == "许" })
        }
    }

    func testRepeatedDirectDualLeadersUpgradeOnlyAnExistingSuggestion() throws {
        let people = [reference(0,"许",repeated:true),reference(1,"林")]
        let stable = try block("a",people,p:0.42,v:0.59)
        let baseline = resolve([stable],[])
        XCTAssertEqual(baseline["a"]?.automatic,false)
        XCTAssertEqual(resolve([stable],people)["a"]?.automatic,true)
        let weaker = try block("b",people,p:0.32,v:0.49)
        XCTAssertNil(resolve([weaker],people)["b"]?.visibleName)
        let conflicted = try block("c",people,p:0.42,v:0.59,other:1)
        XCTAssertNil(resolve([conflicted],people)["c"]?.visibleName)
    }

    func testNearbyAnonymousAssociationRequiresUniqueMutualNeighborAndThreePairs() throws {
        let people = [reference(2,"其他")]
        let a = try block("a",people,p:0.62,v:0.765)
        let b = try block("b",people,start:40,p:0.62,v:0.765,environment:8)
        let pair = resolve([a,b],people)
        XCTAssertEqual(pair.count,2)
        XCTAssertTrue(pair.values.allSatisfy { $0.groupOnly && !$0.automatic && $0.visibleName == nil })
        let far = try block("d",people,start:1900,p:0.62,v:0.765,environment:8)
        let tie = try block("e",people,start:80,p:0.62,v:0.765,environment:9)
        XCTAssertTrue(resolve([a,far],people).isEmpty)
        XCTAssertTrue(resolve([a,b,tie],people).isEmpty)
        let sparse = try block("f",people,start:40,count:2,p:0.62,v:0.765,environment:8)
        XCTAssertTrue(resolve([a,sparse],people).isEmpty)
    }
}
