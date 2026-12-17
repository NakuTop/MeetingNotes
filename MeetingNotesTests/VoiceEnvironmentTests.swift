import XCTest
@testable import MeetingNotes

private struct EnvironmentExtractor: VoiceprintExtracting {
    var match: Float = 0.83
    func extractVoiceprint(samples: [Float]) -> VoiceprintEmbedding {
        let x: Float = samples[0] > 0.08 ? match : 1
        let v: [Float] = [x, sqrt(1-x*x)] + Array(repeating: 0, count: 254)
        return .init(values: v, speechSeconds: 7.5, verification: Array(v.prefix(192)))
    }
}

@MainActor private final class NoVoiceUpload: SummarizeAndArchiving, MeetingTitleUpdating {
    func execute(meetingID: UUID) async throws { XCTFail("No upload") }
    func updateTitle(meetingID: UUID, title: String) async throws { XCTFail("No upload") }
}

@MainActor final class VoiceEnvironmentTests: XCTestCase {
    private let pcm = Array(repeating: Float(0.10), count: 128_000)
    private var reader: VoiceprintClipReader {
        .init(reader: VoiceprintTestReader([.init(samples: pcm, startingAt: 0)]))
    }
    private func settings() -> AppSettingsStore {
        let settings = AppSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        settings.localVoiceprintsEnabled = true
        return settings
    }
    private func library(_ bank: VoiceprintTestStore = VoiceprintTestStore(), match: Float = 0.83) -> LocalVoiceprintLibrary {
        LocalVoiceprintLibrary(store: bank, extractor: EnvironmentExtractor(match: match), enabled: true)
    }
    private func meeting(_ repo: MeetingRepository, count: Int = 2, seconds: Double = 8) throws -> UUID {
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        for i in 0..<count {
            let a = 12 * Double(i)
            try repo.appendTranscript(meetingID: id, start: a, end: a + seconds, text: "发言\(i)", speakerID: "room-1")
        }
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 12 * Double(count))
        return id
    }
    private func detail(_ id: UUID, _ repo: MeetingRepository) -> MeetingDetailViewModel {
        let no = NoVoiceUpload()
        let model = MeetingDetailViewModel(meetingID: id, repository: repo, settingsStore: settings(),
            action: no, titleUpdater: no, voiceprintLibrary: library(), voiceprintReader: reader)
        model.load()
        return model
    }

    func testRosterNamesAndEditsWholeGroupAcrossReopen() throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo)
        for name in ["甲", "甲老师"] {
            let model = detail(id, repo)
            let group = try XCTUnwrap(model.voiceGroups().first)
            let panel = try XCTUnwrap(model.voiceprintPanel(for: .init(turn: group.first), group: group))
            XCTAssertEqual(panel.enrollmentName, name == "甲" ? "" : "甲")
            XCTAssertTrue(panel.appliesToGroup)
            panel.enrollmentName = name
            panel.labelOnly()
            let reopened = detail(id, repo)
            XCTAssertEqual(reopened.speakerDisplayNames["room-1"], name)
            XCTAssertEqual(reopened.voiceGroups().count, 1)
            XCTAssertFalse(reopened.canAskAbout(group))
            XCTAssertEqual(try repo.transcripts(meetingID: id).map(\.speakerID), ["room-1", "room-1"])
        }
    }

    func testShortGroupWithNoEligibleVoiceWindowStillRenames() throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo, seconds: 1)
        let model = detail(id,repo)
        let group = try XCTUnwrap(model.voiceGroups().first)
        XCTAssertTrue(group.windows.isEmpty)
        let panel = try XCTUnwrap(model.voiceprintPanel(for: .init(turn:group.first), group:group))
        panel.enrollmentName = "乙"
        panel.labelOnly()
        XCTAssertEqual(model.speakerDisplayNames["room-1"], "乙")
    }

    func testTranscriptDefaultsToOneAndRemembersConfirmedNameWithoutInferringRest() throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo)
        let model = detail(id,repo)
        let target = MeetingTranscriptEditTarget(entry: try XCTUnwrap(repo.canonicalTranscripts(meetingID: id).first))
        let panel = try XCTUnwrap(model.voiceprintPanel(for: target))
        XCTAssertFalse(panel.appliesToGroup)
        XCTAssertNotNil(panel.groupLabel)
        panel.enrollmentName = "乙"
        panel.labelOnly()
        let rows = try repo.transcripts(meetingID: id)
        XCTAssertNotEqual(rows[0].speakerID,rows[1].speakerID)
        XCTAssertNil(model.speakerDisplayNames["room-1"])
        let reopened = detail(id,repo)
        XCTAssertEqual(reopened.voiceprintPanel(for:target)?.enrollmentName, "乙")
        let rest = try XCTUnwrap(reopened.voiceGroups().first { $0.id == "room-1" })
        XCTAssertEqual(rest.priorLabel,"乙")
        XCTAssertFalse(reopened.canAskAbout(rest))
    }

    func testStaleEditorCannotReassignNewerLabel() throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo)
        let model = detail(id,repo)
        let g = try XCTUnwrap(model.voiceGroups().first)
        let panel = try XCTUnwrap(model.voiceprintPanel(for: .init(turn:g.first), group:g))
        try repo.setSpeakerDisplayName(meetingID:id, speakerID:g.id, displayName:"新姓名")
        panel.enrollmentName = "旧姓名"
        panel.labelOnly()
        XCTAssertNil(panel.confirmedLabel)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID:id)[g.id], "新姓名")
    }

    func testConflictingManualNamesNeverMakeAnAlias() throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo,count:3)
        for (i, row) in try repo.transcripts(meetingID:id).prefix(2).enumerated() {
            _ = try repo.assignSpeaker(meetingID:id, transcriptIDs:[row.id],speakerID:nil,createNew:true,displayName:"说话者\(i)")
        }
        XCTAssertTrue(VoiceEnvironment.partialNames(try repo.meeting(id:id)).isEmpty)
    }

    private func cross(_ match: Float = 0.83) async throws -> (VoiceLearningModel, VoiceprintTestStore, MeetingRepository, UUID) {
        let repo = try MeetingRepository.inMemory()
        let source = try meeting(repo,count:1), target = try meeting(repo,count:1)
        let row = try XCTUnwrap(repo.transcripts(meetingID:target).first)
        _ = try repo.assignSpeaker(meetingID:target,transcriptIDs:[row.id],speakerID:nil,createNew:true,displayName:"甲")
        let store = VoiceprintTestStore(), lib = library(store,match:match)
        try await lib.enroll(name:"甲", samples:Array(repeating:0.05,count:128_000),consent:true,
                             source:.init(meetingID:source,track:.master,start:0,end:8))
        let m = VoiceLearningModel(repository:repo,library:lib,reader:reader,settings:settings(),preferred:target)
        m.prepare(across:true)
        await m.job?.value
        return (m,store,repo,target)
    }

    func testManualLabelAcrossMeetingsIsSupplementOnlyWithExplicitConsent() async throws {
        let (m,store,repo,id) = try await cross()
        XCTAssertNil(m.current)
        XCTAssertEqual(m.automatic.first?.verified?.independentOf,id)
        XCTAssertEqual(m.title,"跨会议补样")
        let revision = try repo.meeting(id:id).contentRevision
        m.addAutomatic()
        XCTAssertEqual(store.load()[0].vectors.count,1)
        m.consent = true
        m.addAutomatic()
        await m.job?.value
        XCTAssertEqual(store.load()[0].vectors.count,2)
        XCTAssertEqual(try repo.meeting(id:id).contentRevision,revision)
        m.undo()
        await m.job?.value
        XCTAssertEqual(store.load()[0].vectors.count,1)
    }

    func testUncertainSamplesRequireTwoListensAndNeverAskWho() async throws {
        let (m,store,_,_) = try await cross(0.42)
        XCTAssertTrue(m.automatic.isEmpty)
        XCTAssertNil(m.current)
        XCTAssertNotNil(m.comparison)
        XCTAssertNotNil(m.reference)
        XCTAssertFalse(m.compared)
        m.consent = true
        m.saveComparison()
        await m.job?.value
        XCTAssertEqual(store.load()[0].vectors.count,1)
        m.skipComparison()
        XCTAssertNil(m.comparison)
    }

    func testCrossMeetingChangeInvalidatesPendingBatch() async throws {
        let (m,store,repo,id) = try await cross()
        let speaker = try XCTUnwrap(repo.transcripts(meetingID:id).first?.speakerID)
        try repo.setSpeakerDisplayName(meetingID:id,speakerID:speaker,displayName:"乙")
        m.consent = true
        m.addAutomatic()
        await m.job?.value
        XCTAssertEqual(store.load()[0].vectors.count,1)
    }

    func testSameMeetingCannotProvideOwnIndependentEvidence() async throws {
        let id = UUID(), store = VoiceprintTestStore(), lib = library(store)
        try await lib.enroll(name:"甲", samples:Array(repeating:0.05,count:128_000),consent:true,
                             source:.init(meetingID:id,track:.master,start:0,end:8))
        let observation = try await lib.observe(samples:pcm)
        let o = try XCTUnwrap(observation)
        let independent = try await lib.independentEvidence(o,id:store.load()[0].id,excluding:id)
        XCTAssertFalse(independent)
    }

    func testNamedGroupsAreNotAskedWhenNoProfilesExist() async throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo)
        try repo.setSpeakerDisplayName(meetingID:id,speakerID:"room-1",displayName:"已确认")
        let m = VoiceLearningModel(repository:repo,library:library(),reader:reader,settings:settings(),preferred:id)
        m.prepare()
        await m.job?.value
        XCTAssertNil(m.current)
        XCTAssertEqual(m.total,0)
        XCTAssertNotEqual(m.title,"这是谁？")
    }
}

extension VoiceEnvironmentTests {
    func testQuestionCanNameEntireGroupWithoutLearningOrReasking() async throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo)
        let store = VoiceprintTestStore()
        let m = VoiceLearningModel(repository:repo, library:library(store), reader:reader,
                                   settings:settings(), preferred:id)
        m.prepare()
        await m.job?.value
        XCTAssertEqual(m.current?.question.groupCount,2)
        XCTAssertFalse(m.wholeGroup)
        m.creating = true
        m.newName = "甲"
        m.wholeGroup = true
        m.labelOnly(confirmed:true)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID:id),["room-1":"甲"])
        XCTAssertTrue(store.load().isEmpty)
        m.load(id,includeDeferred:true,deep:true)
        await m.job?.value
        XCTAssertNil(m.current)
        XCTAssertEqual(m.total,0)
        XCTAssertFalse(m.wholeGroup)
    }

    func testGroupWithAudioMarksOriginalGroupOnlyAndKeepsVoiceSeparate() async throws {
        let repo = try MeetingRepository.inMemory(), id = try meeting(repo)
        let view = detail(id,repo)
        let group = try XCTUnwrap(view.voiceGroups().first)
        let panel = try XCTUnwrap(view.voiceprintPanel(for:.init(turn:group.first),group:group))
        panel.enrollmentName = "乙"
        panel.enrollmentConsent = true
        panel.correctAndLearn()
        await panel.operation?.value
        XCTAssertEqual(panel.confirmedLabel,"乙")
        XCTAssertEqual(panel.profiles.first?.sampleCount,1)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID:id),["room-1":"乙"])
        panel.undoLearning()
        await panel.operation?.value
        XCTAssertEqual(panel.profiles.count,0)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID:id),["room-1":"乙"])
    }
}
