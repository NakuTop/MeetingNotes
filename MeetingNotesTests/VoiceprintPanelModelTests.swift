import Foundation
import XCTest
@testable import MeetingNotes

@MainActor
private final class VoiceprintNoNetwork: SummarizeAndArchiving, MeetingTitleUpdating {
    func execute(meetingID: UUID) async throws { XCTFail("Voiceprint flow must not upload") }
    func updateTitle(meetingID: UUID, title: String) async throws { XCTFail("Voiceprint flow must not upload") }
}

@MainActor
final class VoiceprintPanelModelTests: XCTestCase {
    private final class SaveSwitch { var fails = false }
    private var pcm: [Float] { [Float](repeating: 0.1, count: 80_000) }
    private func settings() -> AppSettingsStore {
        let suite = "VoiceprintPanelTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AppSettingsStore(defaults: defaults)
    }
    private func reader() -> VoiceprintClipReader {
        .init(reader: VoiceprintTestReader([.init(samples: pcm, startingAt: 0)]))
    }

    func testSettingsAreOptInAndRapidToggleHonorsLatestValue() async throws {
        let settings = settings()
        XCTAssertFalse(settings.localVoiceprintsEnabled)
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor())
        let model = VoiceprintPanelModel(library: library, reader: reader(), settings: settings,
                                        selection: nil) { _ in XCTFail(); return false }
        model.setEnabled(true)
        model.setEnabled(false)
        model.load()
        await model.operation?.value // waits for the most recent configuration update
        XCTAssertFalse(model.enabled)
        do { _ = try await library.suggest(samples: pcm); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .disabled) }
    }

    func testManagementOnlyPanelCanDeleteExistingDataWithoutEnablingOrMatching() async throws {
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor(), enabled: true)
        try await library.enroll(name: "之前录入的人", samples: pcm, consent: true)
        await library.setEnabled(false)
        let model = VoiceprintPanelModel(library: library, reader: reader(), settings: settings(),
            selection: nil) { _ in XCTFail("Data management must never assign an identity"); return false }
        model.load()
        await model.operation?.value
        XCTAssertFalse(model.enabled)
        XCTAssertEqual(model.profiles.count, 1)
        model.enrollmentName = "不应录入"
        model.enrollmentConsent = true
        model.enroll()
        model.match()
        XCTAssertNil(model.operation)
        XCTAssertNil(model.suggestion)
        model.delete(try XCTUnwrap(model.profiles.first))
        await model.operation?.value
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertFalse(model.enabled)
    }

    func testSuggestionRequiresExplicitClickAndNeverAutomaticallyAppliesName() async throws {
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor(), enabled: true)
        try await library.enroll(name: "测试姓名", samples: pcm, consent: true)
        let settings = settings()
        settings.localVoiceprintsEnabled = true
        var names: [String] = []
        let model = VoiceprintPanelModel(library: library, reader: reader(), settings: settings,
            selection: .init(meetingID: UUID(), start: 0, end: 5, canEnroll: false)) { names.append($0); return true }
        model.match()
        await model.operation?.value
        XCTAssertEqual(model.suggestion?.name, "测试姓名")
        XCTAssertTrue(names.isEmpty)
        model.confirmSuggestion()
        await model.operation?.value
        XCTAssertEqual(names, ["测试姓名"])
        XCTAssertNil(model.suggestion)
        model.confirmSuggestion()
        XCTAssertEqual(names.count, 1)
    }

    func testCancelOrDisableDiscardsLateMatchWithoutUIOrIdentityMutation() async throws {
        for disable in [false, true] {
            let store = VoiceprintTestStore()
            try store.save([.init(id: UUID(), name: "不应应用", modelID: VoiceprintEmbedding.currentModelID,
                embedding: [Float](repeating: 1, count: 256), speechSeconds: 5, createdAt: .now)])
            let extractor = VoiceprintBlockedExtractor()
            let library = LocalVoiceprintLibrary(store: store, extractor: extractor, enabled: true)
            let settings = settings()
            settings.localVoiceprintsEnabled = true
            let model = VoiceprintPanelModel(library: library, reader: reader(), settings: settings,
                selection: .init(meetingID: UUID(), start: 0, end: 5, canEnroll: false)) { _ in XCTFail(); return false }
            model.match()
            let task = model.operation
            await extractor.waitUntilEntered()
            if disable { model.setEnabled(false) } else { model.cancel() }
            let message = model.message
            await extractor.release()
            await task?.value
            XCTAssertNil(model.suggestion)
            XCTAssertFalse(model.isWorking)
            XCTAssertEqual(model.message, message, "Old completion must not change current UI")
        }
    }

    func testDeletedSuggestionCannotBeConfirmed() async throws {
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor(), enabled: true)
        try await library.enroll(name: "已删除", samples: pcm, consent: true)
        let settings = settings()
        settings.localVoiceprintsEnabled = true
        let model = VoiceprintPanelModel(library: library, reader: reader(), settings: settings,
            selection: .init(meetingID: UUID(), start: 0, end: 5, canEnroll: false)) { _ in XCTFail(); return false }
        model.match()
        await model.operation?.value
        XCTAssertNotNil(model.suggestion)
        try await library.deleteAll()
        model.confirmSuggestion()
        await model.operation?.value
        XCTAssertNil(model.suggestion)
        XCTAssertNotNil(model.message)
    }

    func testConfirmedNameChangesOnlySelectedUnknownTurnAndSurvivesFailedSave() async throws {
        for failSave in [false, true] {
            let control = SaveSwitch()
            let repository = try MeetingRepository.inMemory(contextSaver: {
                if control.fails { throw VoiceprintError.storageUnavailable }; try $0.save()
            })
            let id = try repository.createMeeting(mode: .offline, startedAt: .now)
            for index in 0..<2 {
                try repository.appendTranscript(meetingID: id, start: Double(index * 5),
                    end: Double(index * 5 + 5), text: "保持原始文字")
            }
            try repository.finalizeMeeting(id: id, endedAt: .now, activeDuration: 10)
            let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor(), enabled: true)
            try await library.enroll(name: "明确确认", samples: pcm, consent: true)
            let settings = settings()
            settings.localVoiceprintsEnabled = true
            let noNetwork = VoiceprintNoNetwork()
            let viewModel = MeetingDetailViewModel(meetingID: id, repository: repository, settingsStore: settings,
                action: noNetwork, titleUpdater: noNetwork, voiceprintLibrary: library, voiceprintReader: reader())
            let entry = try XCTUnwrap(repository.canonicalTranscripts(meetingID: id).first)
            let panel = try XCTUnwrap(viewModel.voiceprintPanel(for: .init(entry: entry)))
            XCTAssertFalse(try XCTUnwrap(panel.selection).canEnroll)
            panel.match()
            await panel.operation?.value
            XCTAssertNil(try repository.transcripts(meetingID: id).first?.speakerID)
            control.fails = failSave
            panel.confirmSuggestion()
            await panel.operation?.value
            let rows = try repository.transcripts(meetingID: id)
            XCTAssertNil(rows[1].speakerID)
            XCTAssertEqual(rows.map(\.text), ["保持原始文字", "保持原始文字"])
            if failSave {
                XCTAssertNil(rows[0].speakerID)
                XCTAssertTrue(try repository.speakerDisplayNames(meetingID: id).isEmpty)
            } else {
                XCTAssertEqual(rows[0].attributionStatus, .manuallyAssigned)
                XCTAssertEqual(try repository.speakerDisplayNames(meetingID: id)[rows[0].speakerID!], "明确确认")
            }
        }
    }

    func testAutomaticMatchesDoNotWriteNamesAndRejectionSurvivesReopening() async throws {
        let repository = try MeetingRepository.inMemory()
        let settings = settings()
        settings.localVoiceprintsEnabled = true
        let audio = VoiceprintTestReader([.init(samples: pcm, startingAt: 0)])
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor(), enabled: true)
        let noNetwork = VoiceprintNoNetwork()
        func model(_ id: UUID) -> MeetingDetailViewModel {
            MeetingDetailViewModel(meetingID: id, repository: repository, settingsStore: settings,
                action: noNetwork, titleUpdater: noNetwork, voiceprintLibrary: library,
                voiceprintReader: VoiceprintClipReader(reader: audio))
        }
        for scenario in 0...3 {
            let id = try repository.createMeeting(mode: .offline, startedAt: .now)
            for n in 0..<5 {
                try repository.appendTranscript(meetingID: id, start: Double(n), end: Double(n+1),
                    text: "测试短句", speakerID: "room-1")
            }
            for row in try repository.transcripts(meetingID: id) { row.attributionStatus = .attributed }
            try repository.finalizeMeeting(id: id, endedAt: .now, activeDuration: 5)
            let detail = model(id)
            let group = try XCTUnwrap(detail.voiceGroups().first)
            let turn = try XCTUnwrap(group.automatic.first)
            XCTAssertEqual(turn.transcriptIDs.count, 5)
            if scenario == 0 {
                let panel = try XCTUnwrap(detail.voiceprintPanel(for: .init(turn: turn), group: group))
                XCTAssertEqual(panel.selection?.canEnroll, true)
                panel.enrollmentName = "小林"
                panel.enrollmentConsent = true
                panel.applyNameToGroup = true
                panel.enroll()
                await panel.operation?.value
                XCTAssertEqual(detail.speakerDisplayNames["room-1"], "小林")
                continue
            }
            let firstPass = try await detail.familiarVoices()
            let suggestion = try XCTUnwrap(firstPass.first)
            XCTAssertEqual(suggestion.suggestion.name,"小林")
            XCTAssertTrue(detail.speakerDisplayNames.isEmpty)
            let calls = await audio.calls.count
            _ = try await detail.familiarVoices()
            let cachedCalls = await audio.calls.count
            XCTAssertEqual(calls, cachedCalls)
            if scenario == 1 {
                detail.rejectVoice(suggestion)
                let reopened = try await model(id).familiarVoices()
                XCTAssertTrue(reopened.isEmpty)
                let accepted = await detail.acceptVoice(suggestion, wholeGroup: true)
                XCTAssertFalse(accepted)
            } else if scenario == 2 {
                let accepted = await detail.acceptVoice(suggestion, wholeGroup: true)
                XCTAssertTrue(accepted)
                XCTAssertEqual(detail.speakerDisplayNames["room-1"], "小林")
                XCTAssertEqual(try repository.transcripts(meetingID: id).filter { $0.attributionStatus == .attributed }.count, 5)
            } else {
                try await library.deleteAll()
                let accepted = await detail.acceptVoice(suggestion, wholeGroup: true)
                XCTAssertFalse(accepted)
                XCTAssertTrue(detail.speakerDisplayNames.isEmpty)
            }
        }
    }

    func testEnrollmentRequiresFinishedCleanExplicitlyAssignedTurn() throws {
        let repository = try MeetingRepository.inMemory()
        let id = try repository.createMeeting(mode: .offline, startedAt: .now)
        try repository.appendTranscript(meetingID: id, start: 0, end: 5, text: "测试")
        let row = try XCTUnwrap(repository.transcripts(meetingID: id).first)
        let library = LocalVoiceprintLibrary(store: VoiceprintTestStore(), extractor: VoiceprintTestExtractor())
        let noNetwork = VoiceprintNoNetwork()
        let viewModel = MeetingDetailViewModel(meetingID: id, repository: repository, settingsStore: settings(),
            action: noNetwork, titleUpdater: noNetwork, voiceprintLibrary: library, voiceprintReader: reader())
        let entry = try XCTUnwrap(repository.canonicalTranscripts(meetingID: id).first)
        let target = MeetingTranscriptEditTarget(entry: entry)
        XCTAssertNil(viewModel.voiceprintPanel(for: target)?.selection)
        try repository.finalizeMeeting(id: id, endedAt: .now, activeDuration: 5)
        row.attributionStatus = .overlapping
        try repository.assignSpeaker(meetingID: id, transcriptIDs: [row.id], speakerID: nil, createNew: true)
        XCTAssertFalse(try XCTUnwrap(viewModel.voiceprintPanel(for: target)?.selection).canEnroll)
        XCTAssertFalse(try XCTUnwrap(viewModel.voiceprintPanel(for: target)?.selection).canMatch)
        row.automaticSpeakerStatusRawValue = nil
        XCTAssertTrue(try XCTUnwrap(viewModel.voiceprintPanel(for: target)?.selection).canEnroll)
        row.sourceEvidence = .possibleEcho
        XCTAssertFalse(try XCTUnwrap(viewModel.voiceprintPanel(for: target)?.selection).canEnroll)
    }
}

private struct RosterTestExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        VoiceprintEmbedding(values: [1] + [Float](repeating: 0, count: 255), speechSeconds: 5,
                            verification: [1] + [Float](repeating: 0, count: 191))
    }
}

extension VoiceprintPanelModelTests {
    // Automatic recognition requires two independent historical recordings.
    private func rosterReferenceStore() throws -> VoiceprintTestStore {
        let store = VoiceprintTestStore()
        let source = UUID()
        let records = [0.0, 8.0].map { start in
            VoiceSampleRecord(id: UUID(), source: .init(meetingID: source, track: .master,
                start: start, end: start + 5), learned: .now, seconds: 5, verifierID: VoiceprintEmbedding.verifierID,
                verification: [1] + [Float](repeating: 0, count: 191))
        }
        let vector: [Float] = [1] + [Float](repeating: 0, count: 255)
        try store.save([.init(id: UUID(), name: "周", modelID: VoiceprintEmbedding.currentModelID,
                              embedding: vector, speechSeconds: 5, createdAt: .now, records: records,
                              additionalEmbeddings: [vector])])
        return store
    }

    func testPrepareWithAutomaticSummaryOffPreservesNamesAndRestoresSkippedGroups() async throws {
        let repo = try MeetingRepository.inMemory()
        let settings = settings()
        settings.localVoiceprintsEnabled = true
        XCTAssertFalse(settings.automaticSummary)
        let store = try rosterReferenceStore()
        let library = LocalVoiceprintLibrary(store: store, extractor: RosterTestExtractor(), enabled: true)
        let audio = VoiceprintTestReader([.init(samples: pcm, startingAt: 0), .init(samples: pcm, startingAt: 9)])
        let network = VoiceprintNoNetwork()
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        for (start, duration, speaker) in [(0.0,5.0,"room-1"),(6,1,"room-2"),(9,5,"room-1")] {
            try repo.appendTranscript(meetingID: id, start: start, end: start + duration, text: "测试", speakerID: speaker)
        }
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 15)
        let record = try repo.meeting(id: id)
        let original = record.contentRevision
        func detail() -> MeetingDetailViewModel {
            let result = MeetingDetailViewModel(meetingID: id, repository: repo, settingsStore: settings,
                action: network, titleUpdater: network, voiceprintLibrary: library, voiceprintReader: .init(reader: audio))
            result.load()
            return result
        }
        let model = detail()
        model.prepareMeetingVoices()
        model.prepareMeetingVoices()
        await model.waitForVoicePreparation()
        XCTAssertEqual(model.recognizedNames, ["room-1":"周"])
        XCTAssertNil(model.voiceNotice)
        XCTAssertTrue(record.speakerDisplayNames.isEmpty)
        XCTAssertEqual(record.contentRevision, original)
        model.prepareMeetingVoices()
        await model.waitForVoicePreparation()
        let tracks = await audio.calls
        XCTAssertEqual(tracks.count, 1)
        let revision = try XCTUnwrap(model.preparedRevision)
        let roster = model.rosterVersion
        let summary = GeneratedMeetingSummary(suggestedTitle: "测试", overview: "会议内容", keyPoints: [],
                                              decisions: [], actionItems: [], bookmarkInsights: [])
        try repo.saveGeneratedSummary(meetingID: id, generated: summary, model: "test")
        model.load()
        model.prepareMeetingVoices()
        await model.waitForVoicePreparation()
        XCTAssertEqual(model.rosterVersion, roster)
        XCTAssertEqual(model.recognizedNames, ["room-1":"周"])
        let reused = await audio.calls
        XCTAssertEqual(reused.count, 1)
        try await model.saveVoiceRoster(names: ["room-1":"周"], skipped: ["room-2"], revision: original,
                                        libraryRevision: revision, expectedRoster: roster)
        await model.waitForVoicePreparation()
        XCTAssertEqual(record.speakerDisplayNames, ["room-1":"周"])
        XCTAssertEqual(record.contentRevision, original + 2)
        XCTAssertNotEqual(model.rosterVersion, roster)
        do {
            try await model.saveVoiceRoster(names: ["room-2":"旧"], skipped: [], revision: original,
                                            libraryRevision: revision, expectedRoster: roster)
            XCTFail("Changed speaker IDs must invalidate an open form")
        } catch { XCTAssertEqual(error as? VoiceprintError, .staleOperation) }
        XCTAssertTrue(model.recognizedNames.isEmpty)
        let reopened = detail()
        reopened.prepareMeetingVoices()
        await reopened.waitForVoicePreparation()
        XCTAssertEqual(reopened.skippedVoices, ["room-2"])
        reopened.restoreSkippedVoices()
        await reopened.waitForVoicePreparation()
        XCTAssertTrue(reopened.skippedVoices.isEmpty)
        XCTAssertEqual(store.state.withLock { $0.saves }, 1)
        try await library.deleteAll()
        do {
            try await reopened.saveVoiceRoster(names: ["room-2":"旧"], skipped: [], revision: record.contentRevision,
                                                libraryRevision: revision)
            XCTFail("Outdated voice library accepted")
        } catch { XCTAssertEqual(error as? VoiceprintError, .staleOperation) }
        XCTAssertNil(record.speakerDisplayNames["room-2"])
        settings.localVoiceprintsEnabled = false
        reopened.prepareMeetingVoices()
        XCTAssertTrue(reopened.recognizedNames.isEmpty)
        XCTAssertTrue(reopened.voiceProfileNames.isEmpty)
    }
}

private actor PreviewTestExtractor: VoiceprintExtracting, VoiceBoundaryExtracting {
    private var paused = true
    private(set) var entered = false
    func resume() { paused = false }

    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding {
        try await RosterTestExtractor().extractVoiceprint(samples: samples)
    }

    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? {
        .init(values:[0,1] + [Float](repeating:0,count:254),speechSeconds:Double(samples.count)/16_000)
    }

    func separationMask(_ samples: [Float]) async throws -> [Int] {
        entered = true
        while paused { try await Task.sleep(for: .milliseconds(5)) }
        throw VoiceprintError.poorAudio
    }
}

extension VoiceprintPanelModelTests {
    func testRecognizedRosterAvoidsSecondAudioPass() async throws {
        let extractor = PreviewTestExtractor()
        await extractor.resume()
        let library = LocalVoiceprintLibrary(store: try rosterReferenceStore(), extractor: extractor, enabled: true)
        let rows = (0..<40).map { i in
            CanonicalTranscriptEntry(id:UUID(),transcriptIDs:[UUID()],startTime:Double(i*9),
                endTime:Double(i*9+5),text:"测试",speakerID:"room-1",source:.room,
                isManuallyEdited:false,attributionStatus:.attributed)
        }
        let groups = VoiceGroup.make(rows, preserveAll:true)
        let timeline = ContinuousVoiceScan.regions(entries:rows,excluding:[],groups:groups) { _ in .master }
        XCTAssertEqual(timeline[.master]?.count,40)
        let samples = pcm
        let audio = VoiceprintTestReader(rows.map { .init(samples:samples,startingAt:$0.startTime) })
        let result = try await VoiceprintClipReader(reader:audio).prepareRoster(meetingID:UUID(), groups:groups,
            tracks:[.master:groups.flatMap(\.groupingWindows)],library:library,timeline:timeline)
        XCTAssertEqual(result.matches["room-1"]?.automatic,true)
        XCTAssertFalse(result.partial)
        let reads = await audio.calls
        let inferred = await extractor.entered
        XCTAssertEqual(reads.count,1)
        XCTAssertFalse(inferred)
    }

    func testFastRosterIsReadOnlyUntilPassCompletesAndDoesNotSurviveRevocation() async throws {
        for revoke in [false, true] {
            let repo = try MeetingRepository.inMemory()
            let id = try repo.createMeeting(mode: .offline, startedAt: .now)
            for start in [0.0,9.0] {
                try repo.appendTranscript(meetingID:id, start:start, end:start+5, text:"测试", speakerID:"room-1")
            }
            // A second speaker with only short clips still needs the slow pass.
            try repo.appendTranscript(meetingID:id, start:16, end:18, text:"短句一", speakerID:"room-2")
            try repo.appendTranscript(meetingID:id, start:20, end:22, text:"短句二", speakerID:"room-2")
            for row in try repo.transcripts(meetingID:id) { row.attributionStatus = .attributed }
            try repo.finalizeMeeting(id:id, endedAt:.now, activeDuration:22)
            let meeting = try repo.meeting(id:id)
            let settings = settings()
            settings.localVoiceprintsEnabled = true
            let extractor = PreviewTestExtractor()
            let library = LocalVoiceprintLibrary(store: try rosterReferenceStore(), extractor: extractor, enabled: true)
            let short = Array(pcm.prefix(32_000))
            let reader = VoiceprintTestReader([.init(samples:pcm, startingAt:0), .init(samples:pcm, startingAt:9),
                .init(samples:short, startingAt:16), .init(samples:short, startingAt:20)])
            let network = VoiceprintNoNetwork()
            let model = MeetingDetailViewModel(meetingID:id, repository:repo, settingsStore:settings,
                action:network, titleUpdater:network, voiceprintLibrary:library, voiceprintReader:.init(reader:reader))
            model.load()
            model.prepareMeetingVoices()
            for _ in 0..<300 {
                if await extractor.entered { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            let preview = model.voiceResultsID
            let version = model.preparedRevision
            XCTAssertNotNil(version)
            XCTAssertTrue(model.preparingVoices)
            XCTAssertEqual(model.recognizedNames,["room-1":"周"])
            do {
                try await model.saveVoiceRoster(names:model.recognizedNames, skipped:[], revision:meeting.contentRevision,
                    libraryRevision:version, expectedRoster:model.rosterVersion, expectedResults:preview)
                XCTFail("Unfinished automatic names must not be saved")
            } catch { XCTAssertEqual(error as? VoiceprintError,.staleOperation) }
            if revoke { try await library.deleteAll() }
            await extractor.resume()
            await model.waitForVoicePreparation()
            XCTAssertFalse(model.preparingVoices)
            XCTAssertNotEqual(model.voiceResultsID,preview)
            XCTAssertTrue(meeting.speakerDisplayNames.isEmpty)
            if revoke {
                XCTAssertNil(model.preparedRevision)
                XCTAssertTrue(model.recognizedNames.isEmpty)
            } else {
                XCTAssertEqual(model.preparedRevision,version)
                XCTAssertEqual(model.recognizedNames,["room-1":"周"])
                XCTAssertNotNil(model.voiceNotice)
            }
        }
    }

    func testRefreshingRosterPreservesEditedAndSkippedMembershipButUpdatesUntouchedRows() {
        let entries = ["a","b","c","d","e","f","g"].enumerated().map { index, name in
            CanonicalTranscriptEntry(id:UUID(), transcriptIDs:[UUID()], startTime:Double(index*10),
                endTime:Double(index*10+6), text:"测试", speakerID:name, source:.room,
                isManuallyEdited:false, attributionStatus:.attributed)
        }
        let groups = VoiceGroup.make(entries)
        let token = UUID(), profile = UUID()
        let suggestion = VoiceprintSuggestion(profileID:profile, name:"周", similarity:0.95, revision:token)
        func draft(_ buckets:[String]) -> VoiceRosterDraft {
            var matches = [String:PreparedVoice]()
            for ids in buckets {
                let key = UUID()
                for g in groups where ids.contains(g.id) {
                    matches[g.id] = PreparedVoice(suggestion:suggestion, automatic:false, clip:g.first, reviewCluster:key)
                }
            }
            return VoiceRosterDraft(groups:groups, names:[:], matches:matches, skipped:[], revision:0,
                                    libraryRevision:token, options:[])
        }
        let early = draft(["ab","cd"]).rows()
        let final = draft(["abcdefg"])
        let displayed = final.refreshedRows(previous:early, keeping:["a","c","e"], split:[])
        XCTAssertEqual(displayed.map { $0.groups.map(\.id) }, [["a","b"],["c","d"],["e"],["f","g"]])
        let changes = final.displayedChanges(displayed, edits:["a":"林","e":"张"], ignored:["c"])
        XCTAssertEqual(changes.names,["a":"林","b":"林","e":"张"])
        XCTAssertEqual(changes.skip,["c","d"])
        let cleared = draft([]).refreshedRows(previous:displayed, keeping:["a","c","e"], split:[])
        XCTAssertEqual(cleared.first?.groups.map(\.id),["a","b"])
        XCTAssertTrue(cleared.allSatisfy { $0.match == nil })
    }
}
