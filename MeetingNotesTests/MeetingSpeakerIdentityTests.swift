import XCTest
@testable import MeetingNotes

@MainActor private final class IdentityTestActions: SummarizeAndArchiving, MeetingTitleUpdating {
    func execute(meetingID: UUID) async throws { XCTFail("Unexpected document generation") }
    func updateTitle(meetingID: UUID, title: String) async throws { XCTFail("Unexpected title change") }
}

@MainActor
final class MeetingSpeakerIdentityTests: XCTestCase {
    private func fixture(_ repo: MeetingRepository, speakers: [Int] = [2, 1, 3]) throws -> UUID {
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        for (i, number) in speakers.enumerated() {
            let start = Double(i * 12)
            try repo.appendTranscript(meetingID: id, start: start, end: start + 8,
                                      text: "发言\(i)", speakerID: "room-\(number)")
        }
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: Double(speakers.count * 12))
        try repo.setSpeakerDisplayName(meetingID: id, speakerID: "room-2", displayName: "甲")
        try repo.setSpeakerDisplayName(meetingID: id, speakerID: "room-1", displayName: " 甲 ")
        return id
    }

    private func detail(_ repo: MeetingRepository, _ id: UUID) -> MeetingDetailViewModel {
        let settings = AppSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        settings.localVoiceprintsEnabled = true
        let actions = IdentityTestActions()
        let model = MeetingDetailViewModel(meetingID: id, repository: repo, settingsStore: settings,
            action: actions, titleUpdater: actions,
            voiceprintLibrary: LocalVoiceprintLibrary(store: VoiceprintTestStore(),
                extractor: VoiceprintTestExtractor(), enabled: true),
            voiceprintReader: VoiceprintClipReader(reader: VoiceprintTestReader([])))
        model.load()
        return model
    }

    func testOnlyActiveCompleteNamesShareAnIdentity() {
        let people = MeetingSpeakerIdentities(
            names: ["room-1": "甲", "room-10": "甲", "room-2": " 甲\n", "room-4": "甲总", "room-5": " "],
            activeIDs: ["room-2", "room-3", "room-4", "room-5", "room-10"])
        XCTAssertEqual(people.id(forName: "甲"), "room-2")
        XCTAssertEqual(people.members(of: "room-10"), ["room-2", "room-10"])
        XCTAssertEqual(people.members(of: "room-1"), ["room-1"])
        XCTAssertEqual(people.id(forName: "甲总"), "room-4")
        XCTAssertNil(people.id(forName: " "))
        XCTAssertNil(people.id(forName: "说话人 3"))
    }

    func testExistingAliasesHaveOneRosterOneChoiceAndUnchangedRows() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo)
        let record = try repo.meeting(id: id)
        let before = record.contentRevision
        let model = detail(repo, id)
        for groups in [model.voiceGroups(), model.voiceGroups(extended: true)] {
            XCTAssertEqual(groups.map(\.id), ["room-1", "room-3"])
            XCTAssertEqual(groups.map(\.count), [2, 1])
            XCTAssertEqual(groups.first?.windows.compactMap(\.speakerID), ["room-2", "room-1"])
            XCTAssertFalse(model.canAskAbout(groups[0]))
        }
        XCTAssertEqual(model.timelineProjection.speakerOptions.map(\.speakerID), ["room-1", "room-3"])
        XCTAssertEqual(model.timelineProjection.visibleTurns.map(\.speakerID), ["room-1", "room-1", "room-3"])
        XCTAssertEqual(model.speakerReviewCatalog()?.speakerIDs, ["room-1", "room-3"])
        XCTAssertEqual(try repo.transcripts(meetingID: id).map(\.speakerID), ["room-2", "room-1", "room-3"])
        XCTAssertEqual(record.contentRevision, before)
        XCTAssertEqual(detail(repo, id).voiceGroups().count, 2)
    }

    func testRenameFromSecondaryClipThenClearRevealsOriginalIDsOnlyInThisMeeting() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo), other = try fixture(repo)
        let model = detail(repo, id)
        let group = try XCTUnwrap(model.voiceGroups().first)
        let sample = try XCTUnwrap(group.windows.first { $0.speakerID == "room-2" })
        let panel = try XCTUnwrap(model.voiceprintPanel(for: .init(turn: sample), group: group))
        XCTAssertTrue(panel.appliesToGroup)
        XCTAssertEqual(panel.groupSize, 2)
        let before = try repo.meeting(id: id).contentRevision
        panel.enrollmentName = "乙"
        panel.labelOnly()
        XCTAssertEqual(try repo.meeting(id: id).contentRevision, before + 1)
        XCTAssertEqual(model.speakerDisplayNames, ["room-1": "乙", "room-2": "乙"])
        let evidence = try repo.meeting(id: id).speakerNames
        XCTAssertEqual(evidence.first { $0.speakerID == "room-2" }?.evidenceStartTime, 0)
        XCTAssertEqual(evidence.first { $0.speakerID == "room-1" }?.evidenceStartTime, 12)
        XCTAssertTrue(model.clearSpeakerName("room-2"))
        XCTAssertEqual(model.voiceGroups().count, 3)
        XCTAssertEqual(model.timelineProjection.speakerOptions.count, 3)
        XCTAssertTrue(model.speakerDisplayNames.isEmpty)
        XCTAssertEqual(try repo.speakerDisplayNames(meetingID: other), ["room-1": "甲", "room-2": "甲"])
    }

    func testNewMatchingLabelMergesImmediatelyAndInvalidatesStaleEditor() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo)
        let model = detail(repo, id)
        let group = try XCTUnwrap(model.voiceGroups().first)
        let stale = try XCTUnwrap(model.voiceprintPanel(for: .init(turn: group.first), group: group))
        XCTAssertTrue(model.renameSpeaker("room-3", to: "甲"))
        XCTAssertEqual(model.voiceGroups().map(\.count), [3])
        XCTAssertEqual(model.timelineProjection.speakerOptions.map(\.badge.label), ["甲"])
        stale.enrollmentName = "不应写入"
        stale.labelOnly()
        XCTAssertNil(stale.confirmedLabel)
        XCTAssertEqual(detail(repo, id).voiceGroups().map(\.count), [3])
        XCTAssertEqual(Set(model.speakerDisplayNames.values), ["甲"])
    }

    func testSingleSegmentCanJoinAnExistingNameAndRestoreAutomatic() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo, speakers: [2, 3, 1, 3])
        let model = detail(repo, id)
        let turn = try XCTUnwrap(model.timelineProjection.visibleTurns.last)
        XCTAssertEqual(turn.transcriptIDs.count, 1)
        let target = MeetingTranscriptEditTarget(turn: turn)
        let panel = try XCTUnwrap(model.voiceprintPanel(for: target))
        XCTAssertFalse(panel.appliesToGroup)
        panel.enrollmentName = "甲"
        panel.labelOnly()
        XCTAssertEqual(panel.confirmedLabel, "甲")
        XCTAssertEqual(model.voiceGroups().map(\.count), [3, 1])
        XCTAssertEqual(try repo.transcripts(meetingID: id).map(\.speakerID), ["room-2", "room-3", "room-1", "room-1"])
        XCTAssertEqual(model.voiceGroups().last?.priorLabel, "甲")
        XCTAssertTrue(model.assignSpeaker(to: target, speakerID: nil))
        XCTAssertEqual(model.voiceGroups().map(\.count), [2, 2])
        XCTAssertEqual(try repo.transcripts(meetingID: id).last?.speakerID, "room-3")
    }

    func testDifferentPersonOnOneTurnDoesNotRenameOtherAliases() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo, speakers: [2, 1, 2])
        let model = detail(repo, id)
        let turn = try XCTUnwrap(model.timelineProjection.visibleTurns.first)
        let panel = try XCTUnwrap(model.voiceprintPanel(for: .init(turn: turn)))
        XCTAssertEqual(panel.groupSize, 3)
        XCTAssertFalse(panel.appliesToGroup)
        panel.enrollmentName = "乙"
        panel.labelOnly()
        XCTAssertEqual(model.timelineProjection.speakerOptions.map(\.badge.label), ["乙", "甲"])
        XCTAssertEqual(model.voiceGroups().map(\.count), [2, 1])
        XCTAssertEqual(model.speakerDisplayNames["room-2"], "甲")
    }

    func testConfirmRosterSavesOnceAndMergesNamesWithoutChangingRows() throws {
        final class SaveCount { var value = 0 }
        let saves = SaveCount()
        let repo = try MeetingRepository.inMemory(contextSaver: {
            saves.value += 1
            try $0.save()
        })
        let id = try fixture(repo, speakers: [2, 1, 3, 4, 5, 3, 6])
        let meeting = try repo.meeting(id: id)
        let revision = meeting.contentRevision
        let before = try repo.transcripts(meetingID: id).map(SpeakerAssignmentSnapshot.init)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        saves.value = 0
        try repo.confirmSpeakerNames(meetingID: id, expectedRevision: revision, names: [:])
        XCTAssertEqual(saves.value, 0)
        try repo.confirmSpeakerNames(meetingID: id, expectedRevision: revision,
            names: ["room-3": " 乙 ", "room-4": "乙", "room-5": "甲"], now: now)
        XCTAssertEqual(saves.value, 1)
        XCTAssertEqual(meeting.contentRevision, revision + 1)
        XCTAssertEqual(meeting.updatedAt, now)
        XCTAssertEqual(meeting.speakerDisplayNames,
            ["room-1": "甲", "room-2": "甲", "room-3": "乙", "room-4": "乙", "room-5": "甲"])
        let third = try XCTUnwrap(meeting.speakerNames.first { $0.speakerID == "room-3" })
        XCTAssertEqual(third.evidenceStartTime, 24)
        XCTAssertEqual(third.evidenceEndTime, 68)
        XCTAssertEqual(meeting.speakerNames.first { $0.speakerID == "room-4" }?.evidenceStartTime, 36)
        XCTAssertEqual(try repo.transcripts(meetingID: id).map(SpeakerAssignmentSnapshot.init), before)
        XCTAssertEqual(detail(repo, id).voiceGroups().map(\.count), [3, 3, 1])
    }

    func testConfirmRosterRejectsStaleConflictingAndInvalidSelectionsAsAUnit() throws {
        let repo = try MeetingRepository.inMemory()
        let id = try fixture(repo, speakers: [1, 2, 3, 4])
        let meeting = try repo.meeting(id: id)
        let revision = meeting.contentRevision
        let original = meeting.speakerDisplayNames
        for (key, value) in [("room-1", "改名"), ("room-2", "甲"), ("room-8", "未知"),
                             ("room-4", " \n "), ("room-4", String(repeating: "甲", count: 41))] {
            XCTAssertThrowsError(try repo.confirmSpeakerNames(meetingID: id, expectedRevision: revision,
                names: ["room-3": "乙", key: value]))
            XCTAssertEqual(meeting.speakerDisplayNames, original)
            XCTAssertEqual(meeting.contentRevision, revision)
        }
        try repo.setSpeakerDisplayName(meetingID: id, speakerID: "room-4", displayName: "新标注")
        XCTAssertThrowsError(try repo.confirmSpeakerNames(meetingID: id, expectedRevision: revision,
            names: ["room-3": "乙"]))
        XCTAssertNil(meeting.speakerDisplayNames["room-3"])
        XCTAssertEqual(meeting.speakerDisplayNames["room-4"], "新标注")
        XCTAssertEqual(meeting.contentRevision, revision + 1)
    }

    func testConfirmRosterRollsBackEveryInsertionAndCanRetry() throws {
        enum Failure: Error { case save }
        final class Switch { var fail = false }
        let control = Switch()
        let repo = try MeetingRepository.inMemory(contextSaver: {
            if control.fail { throw Failure.save }
            try $0.save()
        })
        let id = try fixture(repo, speakers: [1, 2, 3, 4])
        let meeting = try repo.meeting(id: id)
        let revision = meeting.contentRevision
        let previous = meeting.updatedAt
        meeting.notionSyncState = .failed
        meeting.notionSyncErrorCode = "previous"
        let names = ["room-3": "乙", "room-4": "丙"]
        control.fail = true
        XCTAssertThrowsError(try repo.confirmSpeakerNames(meetingID: id, expectedRevision: revision, names: names))
        XCTAssertEqual(meeting.speakerDisplayNames, ["room-1": "甲", "room-2": "甲"])
        XCTAssertEqual(meeting.updatedAt, previous)
        XCTAssertEqual(meeting.contentRevision, revision)
        XCTAssertEqual(meeting.notionSyncState, .failed)
        XCTAssertEqual(meeting.notionSyncErrorCode, "previous")
        control.fail = false
        try repo.confirmSpeakerNames(meetingID: id, expectedRevision: revision, names: names)
        XCTAssertEqual(try repo.count(SpeakerNameRecord.self), 4)
        XCTAssertEqual(meeting.speakerNames.count, 4)
        XCTAssertEqual(meeting.contentRevision, revision + 1)
        XCTAssertEqual(meeting.notionSyncState, .localOnly)
        XCTAssertNil(meeting.notionSyncErrorCode)
    }

    func testRollbackOfRenameAndClearDoesNotSplitIdentity() throws {
        enum Failure: Error { case save }
        final class Switch { var fail = false }
        let control = Switch()
        let repo = try MeetingRepository.inMemory(contextSaver: {
            if control.fail { throw Failure.save }
            try $0.save()
        })
        let id = try fixture(repo)
        let model = detail(repo, id)
        let before = try repo.meeting(id: id).contentRevision
        control.fail = true
        XCTAssertFalse(model.renameSpeaker("room-1", to: "新名"))
        XCTAssertEqual(model.speakerDisplayNames, ["room-1": "甲", "room-2": "甲"])
        XCTAssertFalse(model.clearSpeakerName("room-2"))
        XCTAssertEqual(try repo.meeting(id: id).contentRevision, before)
        XCTAssertEqual(model.speakerDisplayNames, ["room-1": "甲", "room-2": "甲"])
        XCTAssertEqual(try repo.meeting(id: id).speakerNames.count, 2)
        control.fail = false
        XCTAssertTrue(model.renameSpeaker("room-2", to: "乙"))
        XCTAssertEqual(model.speakerDisplayNames, ["room-1": "乙", "room-2": "乙"])
    }

    func testRawAudioWindowsNeverSpanAliasBoundariesAndAppendMatchesFreshBuild() throws {
        let names = ["room-1": "甲", "room-2": "甲"]
        let entries: [CanonicalTranscriptEntry] = ["room-1", "room-2", "room-2", "room-1"].enumerated().map { i, id in
            let time = Double(i * 3)
            return CanonicalTranscriptEntry(id: UUID(), transcriptIDs: [UUID()], startTime: time,
                endTime: time + 3, text: "原文", speakerID: id, source: .room, isManuallyEdited: false,
                attributionStatus: .attributed)
        }
        let group = try XCTUnwrap(VoiceGroup.make(entries, names: names).first)
        XCTAssertEqual(group.windows.map(\.speakerID), ["room-2"])
        XCTAssertEqual(group.windows.first?.transcriptIDs, entries[1...2].flatMap(\.transcriptIDs))
        let cache = MeetingTimelineProjectionCache()
        for count in 2...4 {
            let data = Array(entries.prefix(count))
            let snapshot = cache.snapshot(version: .init(contentRevision: count, draftBoundaryRevision: 0),
                transcripts: data, bookmarks: [], notes: [], screenshots: [], customSpeakerNames: names)
            let raw = TranscriptDisplayPolicy.turns(from: data, bookmarks: [])
            XCTAssertEqual(snapshot.visibleTurns.map(\.transcriptIDs), raw.map(\.transcriptIDs))
            XCTAssertEqual(snapshot.speakerOptions.count, 1)
        }
        XCTAssertEqual(cache.incrementalAppendCount, 2)
    }

    func testReviewKeepsDistinctEvidenceAndOnlyAppliesCheckedRows() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo, speakers: [2, 1, 3, 3])
        let rows = try repo.transcripts(meetingID: id)
        for (i, row) in rows.suffix(2).enumerated() {
            row.speakerID = nil
            row.attributionStatus = .uncertain
            row.reviewHint = .init(candidateSpeakerID: "room-\(i + 1)", reason: .insufficientCoverage,
                                   coverage: 0.4, margin: 0.4)
        }
        let catalog = MeetingSpeakerReviewCatalog.make(meeting: try repo.meeting(id: id))
        XCTAssertEqual(catalog.groups.map(\.id), ["room-1"])
        XCTAssertEqual(catalog.speakerIDs, ["room-1"])
        XCTAssertEqual(catalog.totalUncertainCount, 2)
        let checked = try XCTUnwrap(catalog.groups.first?.items.last)
        XCTAssertEqual(checked.rows.first?.hint.candidateSpeakerID, "room-2")
        let receipt = try repo.assignSpeakerBatch(meetingID: id, preview: checked.rows, speakerID: "room-1")
        XCTAssertNil(rows[2].speakerID)
        XCTAssertEqual(rows[3].speakerID, "room-1")
        try repo.undoSpeakerBatch(receipt)
        XCTAssertNil(rows[3].speakerID)
        XCTAssertEqual(rows[3].reviewHint?.candidateSpeakerID, "room-2")
    }

    func testLearningBalancesOnePersonAndKeepsTheSourceOfEachSample() throws {
        let repo = try MeetingRepository.inMemory(), id = try fixture(repo, speakers: [2, 1])
        let model = detail(repo, id)
        let plan = VoiceLearning.plan(groups: model.voiceGroups(extended: true), meeting: id,
                                      online: false, names: model.speakerDisplayNames, profiles: [])
        XCTAssertEqual(plan.map(\.speaker), ["room-2", "room-1"])
        XCTAssertEqual(Set(plan.map(\.groupKey)).count, 1)
        XCTAssertEqual(VoiceLearning.rounds(plan, perSpeaker: 1).count, 1)
        XCTAssertEqual(plan.map(\.label), ["甲", "甲"])
    }
}
