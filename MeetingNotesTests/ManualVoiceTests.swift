import Foundation
import XCTest
@testable import MeetingNotes

private struct ManualTestKey: VoiceprintKeyProviding {
    func key(createIfMissing: Bool) throws -> Data { Data(repeating: 7, count: 32) }
}

private struct ManualTestExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) throws -> VoiceprintEmbedding {
        if samples[0] > 0.3 || (samples[0] > 0.24 && samples.count > 96_000) {
            throw VoiceprintError.multipleSpeakers
        }
        let i = Int((samples[0] * 100).rounded())
        var v = [Float](repeating: 0, count: 256)
        v[i] = 1
        if i == 20 { v[5] = 0.8; v[i] = 0.6 }
        if i == 21 { v[5] = 0.79; v[20] = sqrt(1 - 0.79 * 0.79); v[i] = 0 }
        return .init(values: v, speechSeconds: 7.5, verification: Array(v.prefix(192)))
    }
}

@MainActor
final class ManualVoiceTests: XCTestCase {
    private func audio(_ level: Float = 0.10) -> [Float] { .init(repeating: level, count: 128_000) }
    private func src(_ meeting: UUID = UUID()) -> VoiceSampleSource {
        .init(meetingID: meeting, track: .master, start: 0, end: 8)
    }
    private func settings() -> AppSettingsStore {
        let result = AppSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        result.localVoiceprintsEnabled = true
        return result
    }
    private func seeded(_ store: any VoiceprintStoring) async throws -> LocalVoiceprintLibrary {
        let library = LocalVoiceprintLibrary(store: store, extractor: ManualTestExtractor(), enabled: true)
        try await library.enroll(name: "甲", samples: audio(0.05), consent: true, source: src())
        return library
    }
    private func offer(_ library: LocalVoiceprintLibrary, source: VoiceSampleSource,
                       level: Float = 0.10) async throws -> ManualVoiceOffer {
        do {
            _ = try await library.learn(name: "甲", samples: audio(level), consent: true, source: source,
                                        correcting: true, offerManual: true)
            XCTFail("No save before explicit confirmation")
            throw VoiceprintError.inconsistent
        } catch let offer as ManualVoiceOffer { return offer }
    }

    func testDefaultStillRejectsAndManualRecordOnlyHelpsListeningInOtherMeetings() async throws {
        let store = VoiceprintTestStore()
        let lib = try await seeded(store)
        let original = store.load()[0]
        let m = UUID()
        do {
            _ = try await lib.learn(name: "甲", samples: audio(), consent: true, source: src(m), addingTo: original.id)
            XCTFail()
        } catch { XCTAssertEqual(error as? VoiceprintError, .verificationMismatch) }
        let item = try await offer(lib, source: src(m))
        do { _ = try await lib.keepForReview(item, consent: false); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .consentRequired) }
        XCTAssertEqual(store.state.withLock { $0.saves }, 1)
        let token = try await lib.keepForReview(item, consent: true)
        let profiles = try await lib.summaries()
        XCTAssertEqual(profiles[0].activeCount, 1)
        XCTAssertEqual(profiles[0].sampleCount, 2)
        XCTAssertTrue(profiles[0].samples[1].manual)
        XCTAssertEqual(store.load()[0].vectors, original.vectors)
        let result = try await lib.observe(samples: audio())
        let observation = try XCTUnwrap(result)
        XCTAssertNil(observation.direct)
        let hint = try await lib.reviewHint(for: observation, source: src())
        let same = try await lib.reviewHint(for: observation, source: src(m))
        XCTAssertEqual(hint, original.id)
        XCTAssertNil(same)
        XCTAssertNil(VoiceLearning.automatic(observation, speech: 7.5, source: src(), label: "甲", profiles: profiles))
        XCTAssertNil(store.load()[0].outside(UUID())?.reviewClips)
        try await lib.undoLearning(token)
        XCTAssertNil(store.load()[0].reviewClips)
        do { _ = try await lib.keepForReview(item, consent: true); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .staleOperation) }
    }

    func testEncryptedRoundTripDeletionAndUndoKeepOriginal() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bank = EncryptedVoiceprintStore(directory: folder, keys: ManualTestKey())
        let library = try await seeded(bank)
        let original = try bank.load()[0]
        XCTAssertNil(original.reviewClips)
        let proposal = try await offer(library, source: src())
        _ = try await library.keepForReview(proposal, consent: true)
        let reopened = LocalVoiceprintLibrary(store: bank, extractor: ManualTestExtractor(), enabled: true)
        let people = try await reopened.summaries()
        XCTAssertEqual(people[0].samples.last?.id, proposal.id)
        XCTAssertTrue(people[0].samples.last?.manual == true)
        do { _ = try await reopened.removeSample(profile: original.id, sample: people[0].samples[0].id); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .manualDependency) }
        let token = try await reopened.removeSample(profile: original.id, sample: proposal.id)
        XCTAssertEqual(try bank.load()[0].reviewClips?.count, 0)
        try await reopened.undoLearning(token)
        XCTAssertEqual(try bank.load()[0].reviewClips?.first?.id, proposal.id)
        XCTAssertEqual(try bank.load()[0].vectors, original.vectors)
        let bytes = try Data(contentsOf: folder.appendingPathComponent("profiles-v1.aesgcm"))
        XCTAssertNil(bytes.range(of: Data("reviewClips".utf8)))
    }

    func testManualCannotBypassQualityOwnershipOrFailedStorage() async throws {
        let store = VoiceprintTestStore()
        let lib = try await seeded(store)
        do { _ = try await offer(lib, source: src(), level: 0.4); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .multipleSpeakers) }
        let m = UUID()
        let item = try await offer(lib, source: src(m))
        store.state.withLock { $0.failSave = true }
        do { _ = try await lib.keepForReview(item, consent: true); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .storageUnavailable) }
        XCTAssertNil(store.load()[0].reviewClips)
        store.state.withLock { $0.failSave = false }
        _ = try await lib.keepForReview(item, consent: true)
        do { _ = try await offer(lib, source: src(m)); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .duplicateSample) }
        do {
            _ = try await lib.learn(name: "乙", samples: audio(), consent: true, source: src(m),
                                    correcting: true, offerManual: true)
            XCTFail()
        } catch { XCTAssertEqual(error as? VoiceprintError, .ownedByAnother) }
        XCTAssertEqual(store.load().count, 1)
        XCTAssertEqual(store.load()[0].reviewClips?.count, 1)
    }

    func testFullDurationKeepsAllOriginalsAndBoundsSeparateManualList() async throws {
        let bank = VoiceprintTestStore()
        _ = try await seeded(bank)
        var copy = bank.load()[0]
        copy.additionalEmbeddings = Array(repeating: copy.embedding, count: 14)
        copy.records = (0..<15).map { _ in
            VoiceSampleRecord(id: UUID(), source: .init(meetingID: UUID(), track: .master, start: 0, end: 20),
                              learned: .now, seconds: 20, verifierID: VoiceprintEmbedding.verifierID,
                              verification: Array(copy.embedding.prefix(192)), quality: 1)
        }
        try bank.save([copy])
        let lib = LocalVoiceprintLibrary(store: bank, extractor: ManualTestExtractor(), enabled: true)
        for i in 10...14 {
            let item = try await offer(lib, source: src(), level: Float(i)/100)
            XCTAssertEqual(item.reason, .sampleLimit)
            _ = try await lib.keepForReview(item, consent: true)
        }
        do { _ = try await offer(lib, source: src(), level: 0.15); XCTFail() }
        catch { XCTAssertEqual(error as? VoiceprintError, .manualLimit) }
        XCTAssertEqual(bank.load()[0].vectors, copy.vectors)
        XCTAssertEqual(bank.load()[0].reviewClips?.count, 5)
    }

    func testPanelCanChooseLabelOnlyOrConfirmManualSample() async throws {
        let store = VoiceprintTestStore()
        let lib = try await seeded(store)
        let prefs = settings()
        var labels: [String] = []
        func panel(_ usable: Bool) -> VoiceprintPanelModel {
            VoiceprintPanelModel(library: lib,
                reader: VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: audio(), startingAt: 0)])),
                settings: prefs, selection: .init(meetingID: UUID(), start: 0, end: 8, canEnroll: usable)) {
                labels.append($0); return true
            }
        }
        let p = panel(true)
        p.load()
        await p.operation?.value
        p.enrollmentName = " 甲 "
        p.enrollmentConsent = true
        p.correctAndLearn()
        await p.operation?.value
        XCTAssertNotNil(p.manualOffer)
        XCTAssertTrue(labels.isEmpty)
        p.labelOnly()
        XCTAssertNil(p.manualOffer)
        XCTAssertEqual(labels, ["甲"])
        XCTAssertNil(store.load()[0].reviewClips)
        p.enrollmentConsent = true
        p.correctAndLearn()
        await p.operation?.value
        let item = try XCTUnwrap(p.manualOffer)
        p.keepManual(item)
        await p.operation?.value
        XCTAssertEqual(store.load()[0].reviewClips?.first?.id, item.id)
        XCTAssertEqual(labels, ["甲", "甲"])
        p.undoLearning()
        await p.operation?.value
        XCTAssertNil(store.load()[0].reviewClips)
        prefs.localVoiceprintsEnabled = false
        let short = panel(false)
        short.enrollmentName = "乙"
        short.labelOnly()
        XCTAssertEqual(labels, ["甲", "甲", "乙"])
    }

    func testQuestionAllowsExplicitAnswerWithNoPlaybackButNeverSilentlyRenames() async throws {
        let repo = try MeetingRepository.inMemory()
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        try repo.appendTranscript(meetingID: id, start: 0, end: 8, text: "发言", speakerID: "room-1")
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 8)
        let store = VoiceprintTestStore()
        let lib = try await seeded(store)
        let model = VoiceLearningModel(repository: repo, library: lib,
            reader: VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: audio(), startingAt: 0)])),
            settings: settings(), preferred: id)
        model.prepare()
        await model.job?.value
        XCTAssertNotNil(model.current)
        XCTAssertFalse(model.heard)
        model.chosen = store.load()[0].id
        model.consent = true
        model.addOne(confirmed: true)
        await model.job?.value
        let item = try XCTUnwrap(model.manualOffer)
        model.keepManual(item)
        await model.job?.value
        XCTAssertEqual(store.load()[0].reviewClips?.count, 1)
        XCTAssertTrue(try repo.meeting(id: id).speakerDisplayNames.isEmpty)
        model.undo()
        await model.job?.value
        model.load(id)
        await model.job?.value
        model.chosen = store.load()[0].id
        model.labelOnly(confirmed: true)
        XCTAssertTrue(try repo.meeting(id: id).speakerDisplayNames.values.contains("甲"))
        XCTAssertNil(store.load()[0].reviewClips)
    }

    func testPanelAndQuestionShareManualChoiceAndRosterStartsCollapsed() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("MeetingNotes/Views")
        func source(_ name: String) throws -> String {
            try String(contentsOf: views.appendingPathComponent(name + ".swift"), encoding: .utf8)
        }
        let roster = try source("VoiceRosterView")
        XCTAssertTrue(roster.contains("private var expanded = false"))
        XCTAssertTrue(roster.contains("DisclosureGroup(isExpanded: $expanded)"))
        for name in ["VoiceprintLibraryView", "VoiceLearningView"] {
            let view = try source(name)
            XCTAssertTrue(view.contains(".manualVoiceConfirmation(offer: $model.manualOffer"))
            XCTAssertEqual(view.components(separatedBy: ".buttonStyle(.borderedProminent)").count, 2)
            XCTAssertFalse(view.contains("!model.heard"))
        }
    }

    func testCloseRivalGivesExplicitChoiceWithoutChangingEitherAutomaticProfile() async throws {
        let bank = VoiceprintTestStore()
        let lib = try await seeded(bank)
        try await lib.enroll(name: "乙", samples: audio(0.20), consent: true, source: src())
        let before = bank.load()
        let proposal = try await offer(lib, source: src(), level: 0.21)
        XCTAssertEqual(proposal.reason, .competingVoice)
        XCTAssertNil(bank.load()[0].reviewClips)
        _ = try await lib.keepForReview(proposal, consent: true)
        let after = bank.load()
        XCTAssertEqual(after.map(\.vectors), before.map(\.vectors))
        XCTAssertEqual(after[0].reviewClips?.first?.id, proposal.id)
        XCTAssertNil(after[1].reviewClips)
    }

    func testTypedExistingNameWithMarkAndRememberRequiresConfirmationForMismatch() async throws {
        let repo = try MeetingRepository.inMemory()
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        try repo.appendTranscript(meetingID: id, start: 0, end: 8, text: "发言", speakerID: "room-1")
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 8)
        let bank = VoiceprintTestStore()
        let lib = try await seeded(bank)
        let model = VoiceLearningModel(repository: repo, library: lib,
            reader: VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: audio(), startingAt: 0)])),
            settings: settings(), preferred: id)
        model.prepare()
        await model.job?.value
        model.creating = true
        model.newName = " 甲 "
        model.consent = true
        model.addOne(confirmed: true, mark: true)
        await model.job?.value
        let proposal = try XCTUnwrap(model.manualOffer)
        XCTAssertTrue(try repo.meeting(id: id).speakerDisplayNames.isEmpty)
        XCTAssertNil(bank.load()[0].reviewClips)
        model.keepManual(proposal)
        await model.job?.value
        XCTAssertEqual(bank.load().count, 1)
        XCTAssertEqual(bank.load()[0].reviewClips?.count, 1)
        XCTAssertTrue(try repo.meeting(id: id).speakerDisplayNames.values.contains("甲"))
        model.undo()
        await model.job?.value
        XCTAssertNil(bank.load()[0].reviewClips)
        XCTAssertTrue(try repo.meeting(id: id).speakerDisplayNames.values.contains("甲"))
    }
}

extension ManualVoiceTests {
    func testMixedClipLabelsAndDoesNotEnrollWithoutSeparateConfirmation() async throws {
        let store = VoiceprintTestStore()
        let lib = LocalVoiceprintLibrary(store: store, extractor: ManualTestExtractor(), enabled: true)
        var labels = [String]()
        let panel = VoiceprintPanelModel(library: lib,
            reader: VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: audio(0.25), startingAt: 0)])),
            settings: settings(), selection: .init(meetingID: UUID(), start: 0, end: 8, canEnroll: true)) {
            labels.append($0); return true
        }
        panel.enrollmentName = "甲"
        panel.enrollmentConsent = true
        panel.correctAndLearn()
        await panel.operation?.value
        XCTAssertEqual(labels, ["甲"])
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertNil(panel.manualOffer)
        let recovery = try XCTUnwrap(panel.recovery)
        recovery.findNext()
        await recovery.job?.value
        let item = try XCTUnwrap(recovery.excerpt)
        XCTAssertEqual(item.source.startMS, 1000)
        XCTAssertEqual(item.source.endMS, 7000)
        recovery.confirm(item, consent: false)
        XCTAssertTrue(store.load().isEmpty)
        recovery.confirm(item, consent: true)
        await recovery.job?.value
        panel.closeRecovery()
        await panel.operation?.value
        XCTAssertEqual(store.load().first?.records?.first?.source, item.source)
        panel.undoLearning()
        await panel.operation?.value
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertEqual(labels, ["甲"])
    }

    func testUnusableAudioAndVoiceOnlyDoNotMixNameAndSampleOutcomes() async throws {
        for mark in [true, false] {
            for level: Float in [0, 0.4] {
                let store = VoiceprintTestStore()
                let lib = try await seeded(store)
                var labels = [String]()
                let panel = VoiceprintPanelModel(library: lib, reader: VoiceprintClipReader(
                    reader: VoiceprintTestReader([.init(samples: audio(level), startingAt: 0)])),
                    settings: settings(), selection: .init(meetingID: UUID(), start: 0, end: 8, canEnroll: true)) {
                    labels.append($0); return true
                }
                panel.load()
                await panel.operation?.value
                panel.enrollmentName = "甲"
                panel.enrollmentConsent = true
                if mark { panel.correctAndLearn() } else { panel.enroll() }
                await panel.operation?.value
                XCTAssertEqual(labels, mark ? ["甲"] : [])
                let retry = try XCTUnwrap(panel.recovery)
                retry.findNext()
                await retry.job?.value
                XCTAssertNil(retry.excerpt)
                XCTAssertTrue(retry.exhausted)
                XCTAssertEqual(store.state.withLock { $0.saves }, 1)
            }
        }
    }

    func testQuestionWithNoKnownProfilesCanStillMarkMixedTurn() async throws {
        let repo = try MeetingRepository.inMemory()
        let id = try repo.createMeeting(mode: .offline, startedAt: .now)
        try repo.appendTranscript(meetingID: id, start: 0, end: 8, text: "发言", speakerID: "room-1")
        for row in try repo.transcripts(meetingID: id) { row.attributionStatus = .attributed }
        try repo.finalizeMeeting(id: id, endedAt: .now, activeDuration: 8)
        let bank = VoiceprintTestStore()
        let lib = LocalVoiceprintLibrary(store: bank, extractor: ManualTestExtractor(), enabled: true)
        let model = VoiceLearningModel(repository: repo, library: lib,
            reader: VoiceprintClipReader(reader: VoiceprintTestReader([.init(samples: audio(0.4), startingAt: 0)])),
            settings: settings(), preferred: id)
        model.prepare()
        await model.job?.value
        model.creating = true
        model.newName = "甲"
        model.consent = true
        model.addOne(confirmed: true, mark: true)
        await model.job?.value
        XCTAssertTrue(try repo.meeting(id: id).speakerDisplayNames.values.contains("甲"))
        XCTAssertTrue(bank.load().isEmpty)
        XCTAssertNotNil(model.recovery)
        XCTAssertNil(model.current)
    }
}

extension ManualVoiceTests {
    func testPlaybackPCMDoesNotChangeAndHonorsCancellation() async throws {
        let samples = audio()
        let result = try await VoiceReviewModel.playbackData(samples)
        XCTAssertTrue(result == BailianASR.wav(samples))
        XCTAssertEqual(result.count, 44 + 2 * samples.count)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VoiceReviewModel.playbackData(samples)
        }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {}
    }
}
