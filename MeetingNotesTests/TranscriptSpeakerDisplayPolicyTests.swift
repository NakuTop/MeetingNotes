import XCTest
@testable import MeetingNotes

final class TranscriptSpeakerDisplayPolicyTests: XCTestCase {
    @MainActor
    func testUncertaintyMetadataSurvivesWithoutClaimingASpecificIdentity() {
        let transcript = TranscriptRecord(startTime: 0, endTime: 2, text: "需要核对的发言", isFinal: true,
                                          sourceRawValue: TranscriptAudioSource.room.rawValue,
                                          attributionStatus: .overlapping, sourceEvidence: .possibleEcho)
        let entries = TranscriptDisplayPolicy.entries(from: [transcript])
        XCTAssertEqual(entries.first?.attributionStatus, .overlapping)
        XCTAssertEqual(entries.first?.sourceEvidence, .possibleEcho)
        let turns = TranscriptDisplayPolicy.turns(from: [transcript], bookmarks: [])
        XCTAssertEqual(turns.first?.attributionStatus, .overlapping)
        XCTAssertEqual(turns.first?.sourceEvidence, .possibleEcho)
        XCTAssertEqual(TranscriptSpeakerDisplayPolicy.badge(speakerID: nil, source: .room,
                                                           attributionStatus: .overlapping)?.label, "多人同时发言")
        XCTAssertEqual(TranscriptSpeakerDisplayPolicy.badge(speakerID: nil, source: .room,
                                                           attributionStatus: .uncertain)?.label, "待确认")
    }

    func testUncertainBadgeDoesNotClaimAGroupName() {
        let badge = TranscriptSpeakerDisplayPolicy.badge(
            speakerID: "room-2", source: .room,
            customNames: ["room-2": "候选姓名"], attributionStatus: .uncertain
        )
        XCTAssertEqual(badge?.label, "待确认")
        XCTAssertEqual(TranscriptSpeakerLabelPolicy.label(
            speakerID: "room-2", source: .room,
            customNames: ["room-2": "候选姓名"], attributionStatus: .uncertain
        ), "待确认")
    }

    func testManualAssignmentStillShowsRenamedSpeakerWithStablePalette() {
        let automatic = TranscriptSpeakerDisplayPolicy.badge(speakerID: "room-2", source: .room)
        let manual = TranscriptSpeakerDisplayPolicy.badge(
            speakerID: "room-2", source: .room,
            customNames: ["room-2": "已确认姓名"], attributionStatus: .manuallyAssigned
        )
        XCTAssertEqual(manual?.label, "已确认姓名")
        XCTAssertEqual(manual?.paletteIndex, automatic?.paletteIndex)
    }
    func testMixedMasterSpeakersGetNeutralLabelsWithoutClaimingLocalOrRemote() {
        XCTAssertEqual(TranscriptSpeakerLabelPolicy.label(speakerID: "speaker-2", source: .mixed), "说话人 2")
        XCTAssertNil(TranscriptSpeakerLabelPolicy.label(speakerID: "me", source: .mixed))
        XCTAssertNil(TranscriptSpeakerLabelPolicy.label(speakerID: "remote-1", source: .mixed))
    }
    func testSemanticLabelPolicyExactlyMatchesEverySupportedCurrentRule() {
        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "me",
                source: .microphone
            ),
            "我"
        )
        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "remote",
                source: .system
            ),
            "远端"
        )
        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "remote-2",
                source: .system
            ),
            "远端 2"
        )
        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "room-3",
                source: .room
            ),
            "说话人 3"
        )
    }

    func testCustomSpeakerNameOverridesSemanticAndNumberedLabels() {
        let names = [
            "me": "沈明昊",
            "remote-2": "张老师",
            "raw-provider-id": "产品负责人",
        ]

        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "me",
                source: .microphone,
                customNames: names
            ),
            "沈明昊"
        )
        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "remote-2",
                source: .system,
                customNames: names
            ),
            "张老师"
        )
        XCTAssertEqual(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: "raw-provider-id",
                source: .system,
                customNames: names
            ),
            "产品负责人"
        )
        XCTAssertNil(
            TranscriptSpeakerLabelPolicy.label(
                speakerID: nil,
                source: .mixed,
                customNames: names
            )
        )
    }

    func testSpeakerBadgeUsesCustomNameWithoutChangingStableIdentityStyle() {
        XCTAssertEqual(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "remote-2",
                source: .system,
                customNames: ["remote-2": "张老师"]
            ),
            TranscriptSpeakerBadge(
                label: "张老师",
                paletteIndex: 1,
                isLocalUser: false
            )
        )
    }

    func testSemanticLabelPolicyRejectsEveryUnsupportedCurrentRule() {
        let unsupported: [(String?, TranscriptAudioSource)] = [
            (nil, .mixed),
            ("unknown", .system),
            ("remote-2", .mixed),
            ("me", .system),
            ("remote-0", .system),
            ("room--1", .room),
            ("room-1", .microphone)
        ]

        for (speakerID, source) in unsupported {
            XCTAssertNil(
                TranscriptSpeakerLabelPolicy.label(
                    speakerID: speakerID,
                    source: source
                )
            )
        }
    }

    func testKnownSpeakerIDsMapToLocalizedBadges() {
        XCTAssertEqual(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "me",
                source: .microphone
            ),
            TranscriptSpeakerBadge(
                label: "我",
                paletteIndex: 0,
                isLocalUser: true
            )
        )
        XCTAssertEqual(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "remote",
                source: .system
            ),
            TranscriptSpeakerBadge(
                label: "远端",
                paletteIndex: 0,
                isLocalUser: false
            )
        )
        XCTAssertEqual(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "remote-2",
                source: .system
            ),
            TranscriptSpeakerBadge(
                label: "远端 2",
                paletteIndex: 1,
                isLocalUser: false
            )
        )
        XCTAssertEqual(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "room-3",
                source: .room
            ),
            TranscriptSpeakerBadge(
                label: "说话人 3",
                paletteIndex: 2,
                isLocalUser: false
            )
        )
    }

    func testNumberedSpeakerPaletteIndexesAreStableAndBounded() {
        let first = TranscriptSpeakerDisplayPolicy.badge(
            speakerID: "remote-8",
            source: .system
        )
        let repeated = TranscriptSpeakerDisplayPolicy.badge(
            speakerID: "remote-8",
            source: .system
        )
        let room = TranscriptSpeakerDisplayPolicy.badge(
            speakerID: "room-8",
            source: .room
        )

        XCTAssertEqual(first?.paletteIndex, 1)
        XCTAssertEqual(repeated?.paletteIndex, first?.paletteIndex)
        XCTAssertEqual(room?.paletteIndex, first?.paletteIndex)
    }

    func testMissingIdentityShowsTemporaryNumberButInvalidCrossTrackIDsStayRejected() {
        XCTAssertEqual(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: nil,
                source: .mixed
            )?.label, "说话人 1"
        )
        XCTAssertNil(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "unknown",
                source: .system
            )
        )
        XCTAssertNil(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "remote-2",
                source: .mixed
            )
        )
        XCTAssertNil(
            TranscriptSpeakerDisplayPolicy.badge(
                speakerID: "me",
                source: .system
            )
        )
    }

    @MainActor
    func testDisplayEntriesCarryPersistedSpeakerIdentityAndSource() throws {
        let transcript = TranscriptRecord(
            startTime: 2,
            endTime: 3,
            text: "你好",
            isFinal: true,
            speakerID: "remote-2",
            sourceRawValue: TranscriptAudioSource.system.rawValue
        )

        let entry = try XCTUnwrap(
            TranscriptDisplayPolicy.entries(from: [transcript]).first
        )

        XCTAssertEqual(entry.speakerID, "remote-2")
        XCTAssertEqual(entry.source, .system)
    }

    @MainActor
    func testTranscriptDisplayUsesCanonicalCorrectedText() throws {
        let generatedID = UUID()
        let correctionID = UUID()
        let canonical = CanonicalTranscriptEntry(
            id: correctionID,
            transcriptIDs: [generatedID],
            startTime: 2,
            endTime: 4,
            text: "手动修正后的文字",
            speakerID: "room-2",
            source: .room,
            isManuallyEdited: true
        )

        let entry = try XCTUnwrap(
            TranscriptDisplayPolicy.entries(from: [canonical]).first
        )

        XCTAssertEqual(entry.id, correctionID)
        XCTAssertEqual(entry.transcriptIDs, [generatedID])
        XCTAssertEqual(entry.text, "手动修正后的文字")
        XCTAssertEqual(entry.speakerID, "room-2")
        XCTAssertEqual(entry.source, .room)
    }

    @MainActor
    func testMeetingDetailProjectionIncludesPersistedCorrections() throws {
        let repository = try MeetingRepository.inMemory()
        let meetingID = try repository.createMeeting(
            mode: .offline,
            startedAt: Date(timeIntervalSince1970: 100)
        )
        try repository.replaceTranscripts(
            meetingID: meetingID,
            drafts: [
                AttributedTranscriptDraft(
                    transcript: TranscriptDraft(
                        startTime: 2,
                        endTime: 4,
                        text: "生成文字"
                    ),
                    speakerID: "room-2",
                    source: .room
                )
            ],
            sourceRevision: 1
        )
        let transcriptID = try XCTUnwrap(
            repository.transcripts(meetingID: meetingID).first?.id
        )
        try repository.saveTranscriptCorrection(
            meetingID: meetingID,
            transcriptIDs: [transcriptID],
            anchorStartTime: 2,
            anchorEndTime: 4,
            source: .room,
            originalText: "生成文字",
            replacementText: "详情页手动修正文字"
        )
        let meeting = try repository.meeting(id: meetingID)

        let projected = MeetingDetailTranscriptProjection.entries(
            for: meeting
        )
        let displayed = try XCTUnwrap(
            TranscriptDisplayPolicy.entries(from: projected).first
        )

        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(displayed.text, "详情页手动修正文字")
        XCTAssertEqual(displayed.transcriptIDs, [transcriptID])
    }

    @MainActor
    func testAdjacentSameSpeakerEntriesBecomeOneOrderedTurn() throws {
        let firstID = UUID()
        let secondID = UUID()
        let transcripts = [
            TranscriptRecord(
                id: firstID,
                startTime: 0,
                endTime: 2,
                text: " 第一段 ",
                isFinal: true,
                speakerID: "room-1",
                sourceRawValue: TranscriptAudioSource.room.rawValue
            ),
            TranscriptRecord(
                id: secondID,
                startTime: 5,
                endTime: 7,
                text: "第二段",
                isFinal: true,
                speakerID: "room-1",
                sourceRawValue: TranscriptAudioSource.room.rawValue
            ),
        ]

        let turns = TranscriptDisplayPolicy.turns(
            from: transcripts,
            bookmarks: []
        )

        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turn.transcriptIDs, [firstID, secondID])
        XCTAssertEqual(turn.text, "第一段 第二段")
        XCTAssertEqual(turn.startTime, 0)
        XCTAssertEqual(turn.endTime, 7)
        XCTAssertEqual(transcripts.map(\.text), [" 第一段 ", "第二段"])
    }

    @MainActor
    func testPausesDoNotSplitSameSpeakerButIdentityAndBookmarkBoundariesRemain() {
        let transcripts = [
            makeTranscript(start: 0, end: 1, speakerID: "room-1"),
            makeTranscript(start: 2, end: 3, speakerID: "room-2"),
            makeTranscript(start: 10, end: 11, speakerID: "room-2"),
            makeTranscript(start: 12, end: 13, speakerID: nil),
            makeTranscript(start: 14, end: 15, speakerID: nil),
            makeTranscript(start: 29, end: 30, speakerID: "room-3"),
            makeTranscript(start: 34, end: 35, speakerID: "room-3"),
        ]
        let bookmark = BookmarkRecord(timestamp: 0)

        let turns = TranscriptDisplayPolicy.turns(
            from: transcripts,
            bookmarks: [bookmark]
        )

        XCTAssertEqual(turns.count, 6)
        XCTAssertEqual(turns.map(\.isHighlighted), [
            true, true, true, true, true, false,
        ])
    }

    @MainActor
    private func makeTranscript(
        start: TimeInterval,
        end: TimeInterval,
        speakerID: String?
    ) -> TranscriptRecord {
        TranscriptRecord(
            startTime: start,
            endTime: end,
            text: "\(start)",
            isFinal: true,
            speakerID: speakerID,
            sourceRawValue: TranscriptAudioSource.room.rawValue
        )
    }
}

extension TranscriptSpeakerDisplayPolicyTests {
    @MainActor
    func testLongTimelineMatchesWindowIntersectionsAcrossUnsortedBookmarksAndAppend() {
        let entries: [CanonicalTranscriptEntry] = (0..<5_782).map { index in
            let id = UUID()
            let start = Double(index * 2)
            return CanonicalTranscriptEntry(
                id: id, transcriptIDs: [id], startTime: start, endTime: start + (index.isMultiple(of: 5) ? 2 : 1),
                text: "第\(index)句", speakerID: "room-\(index % 6 + 1)", source: .room, isManuallyEdited: false
            )
        }
        let times = (0..<120).map { Double($0 * 96) } + [30, 96, -8]
        let bookmarks = times.reversed().map { BookmarkRecord(timestamp: $0) }
        let full = TranscriptDisplayPolicy.turns(from: entries, bookmarks: bookmarks)
        let prefix = TranscriptDisplayPolicy.turns(from: Array(entries.prefix(2_895)), bookmarks: bookmarks)
        let incremental = TranscriptDisplayPolicy.appending(
            Array(entries.dropFirst(2_895)), to: prefix, bookmarks: bookmarks
        )
        XCTAssertEqual(incremental, full)
        XCTAssertEqual(full.count, entries.count)
        let windows = times.map { BookmarkWindow(bookmarkTime: $0) }
        let expected = entries.map { entry in
            windows.contains { $0.intersects(transcriptStart: entry.startTime, transcriptEnd: entry.endTime) }
        }
        XCTAssertEqual(full.map(\.isHighlighted), expected)
    }

    @MainActor
    func testOverlappingDraftMembershipPreservesBoundariesAndChronology() {
        let ids = (0..<7).map { _ in UUID() }
        func entry(_ index: Int, _ start: Double, _ end: Double, ids: [UUID]) -> CanonicalTranscriptEntry {
            CanonicalTranscriptEntry(
                id: ids[0], transcriptIDs: ids, startTime: start, endTime: end,
                text: String(index), speakerID: "room-1", source: .room, isManuallyEdited: false
            )
        }
        let entries = [
            entry(0, 0, 1, ids: [ids[0]]),
            entry(2, 1, 3, ids: [ids[2], ids[3]]),
            entry(1, 1, 2, ids: [ids[1]]),
            entry(4, 5, 6, ids: [ids[5]]),
            entry(3, 3, 4, ids: [ids[4]]),
            entry(5, 6, 7, ids: [ids[6]])
        ]
        func draft(_ range: ClosedRange<Int>) -> MeetingTranscriptEditTarget {
            MeetingTranscriptEditTarget(
                canonicalEntryID: ids[range.lowerBound], correctionID: nil,
                transcriptIDs: Array(ids[range]), anchorStartTime: 0, anchorEndTime: 7,
                source: .room, originalText: ""
            )
        }
        let turns = TranscriptDisplayPolicy.turns(
            from: entries, bookmarks: [], preservingDraftTargets: [draft(1...2), draft(3...5)]
        )
        XCTAssertEqual(turns.map(\.text), ["0", "1", "2", "3 4", "5"])
        XCTAssertEqual(turns.flatMap(\.transcriptIDs), ids)
    }
}
