import Foundation
import SwiftData
import XCTest
@testable import MeetingNotes

private struct OriginalTestKey: VoiceprintKeyProviding {
    func key(createIfMissing: Bool) throws -> Data { Data(repeating: 9, count: 32) }
}

struct OriginalExtractor: VoiceprintExtracting {
    func extractVoiceprint(samples: [Float]) -> VoiceprintEmbedding {
        let sign: Float = (samples.first ?? 0) > 0 ? 1 : -1
        return .init(values: [sign] + Array(repeating: 0, count: 255),
                     speechSeconds: Double(samples.count) / 16000,
                     verification: [sign] + Array(repeating: 0, count: 191))
    }
}

@MainActor
final class VoiceOriginalTests: XCTestCase {
    private let meetingID = UUID()
    private var source: VoiceSampleSource { .init(meetingID: meetingID, track: .master, start: 0, end: 8) }
    private var pcm: [Float] { Array(repeating: 0.08, count: 128000) }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func library(_ dir: URL, remember: Bool = true) -> LocalVoiceprintLibrary {
        LocalVoiceprintLibrary(store: EncryptedVoiceprintStore(directory: dir, keys: OriginalTestKey()),
                               extractor: OriginalExtractor(), enabled: true, retainOriginals: remember)
    }

    func testAuthenticatedAudioDoesNotExposeSamplesOrAcceptTampering() throws {
        let dir = try directory(), owner = UUID()
        let store = VoiceOriginalStore(directory: dir)
        let clip = try store.seal(pcm, owner: owner, source: source, quality: 1)
        let file = dir.appendingPathComponent("Originals/\(clip.id).gcm")
        var bytes = try Data(contentsOf: file)
        XCTAssertNil(bytes.range(of: pcm.withUnsafeBytes { Data($0.prefix(32)) }))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try store.read(clip, owner: owner), pcm)
        XCTAssertThrowsError(try store.read(clip, owner: UUID()))
        bytes[24] ^= 1
        try bytes.write(to: file)
        XCTAssertThrowsError(try store.read(clip, owner: owner))
        XCTAssertThrowsError(try store.seal(Array(pcm.prefix(80000)), owner: owner, source: source, quality: 1))
    }

    func testConsentSurvivesRelaunchAndCanBeRevoked() throws {
        let key = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let first = AppSettingsStore(defaults: defaults)
        XCTAssertNil(first.rememberVoices)
        first.rememberVoices = true
        XCTAssertEqual(AppSettingsStore(defaults: defaults).rememberVoices, true)
        first.rememberVoices = false
        XCTAssertEqual(AppSettingsStore(defaults: defaults).rememberVoices, false)
    }

    func testArchiveSurvivesRestartAndRebuildPreservesOriginalEnrollment() async throws {
        let dir = try directory()
        let lib = library(dir)
        try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
        let store = EncryptedVoiceprintStore(directory: dir, keys: OriginalTestKey())
        var saved = try store.load()
        let clip = try XCTUnwrap(saved.first?.originals?.first)
        let file = try Data(contentsOf: dir.appendingPathComponent("profiles-v1.aesgcm"))
        XCTAssertNil(file.range(of: clip.key))
        saved[0].originals?[0].primaryModel = "previous-model"
        saved[0].modelID = "previous-model"
        try store.save(saved)
        let rebooted = library(dir)
        let audio = try await rebooted.originalAudio(clip.id, source: source)
        XCTAssertEqual(audio, pcm)
        let wav = try await VoiceReviewModel.playbackData(XCTUnwrap(audio))
        XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8))
        let count = try await rebooted.rebuildOriginals(onlyOutdated: true)
        let again = try await rebooted.rebuildOriginals(onlyOutdated: true)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(again, 0)
        XCTAssertEqual(try store.load()[0].modelID, "previous-model")
        XCTAssertEqual(try store.load()[0].embedding, saved[0].embedding)
        let hit = try await rebooted.suggest(samples: pcm)
        XCTAssertEqual(hit?.profileID, saved[0].id)
        let excluded = try await rebooted.suggest(samples: pcm, excludingMeeting: meetingID)
        XCTAssertNil(excluded)
    }

    func testOriginalRemovalKeepsIndependentEnrolmentAndFailedSavePreservesFiles() async throws {
        let dir = try directory(), stage = VoiceprintTestStore()
        let lib = LocalVoiceprintLibrary(store: stage, extractor: OriginalExtractor(), enabled: true,
                                         retainOriginals: true, originalStore: .init(directory: dir))
        stage.state.withLock { $0.failSave = true }
        do {
            try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
            XCTFail("Expected write failure")
        } catch VoiceprintError.storageUnavailable {}
        let folder = dir.appendingPathComponent("Originals")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        stage.state.withLock { $0.failSave = false }
        try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
        let clip = try XCTUnwrap(stage.load().first?.originals?.first)
        stage.state.withLock { $0.failSave = true }
        do {
            try await lib.removeOriginal(clip.id)
            XCTFail("Expected removal failure")
        } catch VoiceprintError.storageUnavailable {}
        let recovered = try await lib.originalAudio(clip.id, source: source)
        XCTAssertEqual(recovered, pcm)
        stage.state.withLock { $0.failSave = false }
        try await lib.removeOriginal(clip.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        let hit = try await lib.suggest(samples: pcm)
        XCTAssertEqual(hit?.name, "甲")
    }

    func testPurgeRequiresFreshPreviewAndCanRollBack() async throws {
        let dir = try directory(), lib = library(dir)
        let token = await lib.currentRevision()
        try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
        do {
            try await lib.stageVoiceRemoval(meetingID: meetingID, expecting: token)
            XCTFail("Old preview")
        } catch VoiceprintError.staleOperation {}
        try await lib.stageVoiceRemoval(meetingID: meetingID, expecting: lib.currentRevision())
        try await lib.finishVoiceRemoval(meetingID: meetingID, committed: false)
        let restored = try await library(dir).summaries()
        XCTAssertEqual(restored.first?.originals.count, 1)
        try await lib.stageVoiceRemoval(meetingID: meetingID, expecting: lib.currentRevision())
        try await lib.finishVoiceRemoval(meetingID: meetingID, committed: true)
        let final = try await library(dir).summaries()
        XCTAssertTrue(final.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("Originals").path), [])
    }

    func testBackfillNeedsExplicitMatchingLabelsConsentAndCleanTurns() async throws {
        let dir = try directory(), lib = library(dir, remember: false)
        try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
        let key = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = AppSettingsStore(defaults: defaults)
        settings.localVoiceprintsEnabled = true
        let meeting = MeetingRecord(id: meetingID, title: "", mode: .offline, state: .ready, startedAt: .now, endedAt: .now)
        let row = TranscriptRecord(startTime: 0, endTime: 8, text: "x", isFinal: true,
                                   speakerID: "room-1", attributionStatus: .attributed)
        meeting.transcripts = [row]
        let reader = VoiceprintTestReader([.init(samples: pcm, startingAt: 0)])
        let service = VoicePreservation(library: lib, reader: .init(reader: reader), settings: settings)
        let initial = try await service.inspect(meeting)
        XCTAssertEqual(initial.clipCount, 0)
        XCTAssertFalse(initial.available)
        do {
            _ = try await service.collect(meeting)
            XCTFail("Consent required")
        } catch VoiceprintError.consentRequired {}
        settings.rememberVoices = true
        await lib.setRetention(true)
        meeting.speakerNames = [.init(speakerID: "room-1", displayName: "甲", evidenceStartTime: 0, evidenceEndTime: 8)]
        row.sourceEvidence = .possibleEcho
        let rejected = try await service.collect(meeting)
        XCTAssertEqual(rejected, 0)
        row.sourceEvidence = nil
        let before = try await service.inspect(meeting)
        XCTAssertEqual(before.withoutRecording, ["甲"])
        XCTAssertEqual(before.losesIdentity, ["甲"])
        let accepted = try await service.collect(meeting)
        let repeatCount = try await service.collect(meeting)
        let after = try await service.inspect(meeting)
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(repeatCount, 0)
        XCTAssertEqual(after.clipCount, 1)
        XCTAssertTrue(after.withoutRecording.isEmpty)
    }

    func testOriginalsHaveFiveMinuteFrameBudgetAndCannotRelyOnNameAlone() async throws {
        let dir = try directory(), lib = library(dir, remember: false)
        try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
        await lib.setRetention(true)
        let people = try await lib.summaries()
        let owner = try XCTUnwrap(people.first?.id)
        let other = pcm.map { -$0 }
        let mismatch = try await lib.observe(samples: other)
        let rejected = try await lib.keepConfirmed(other, source: source, name: "甲", owner: owner,
                                                   observation: XCTUnwrap(mismatch), consent: true)
        XCTAssertFalse(rejected)
        let long = [Float](repeating: 0.08, count: 320000)
        for _ in 0..<17 {
            let observation = try await lib.observe(samples: long)
            _ = try await lib.keepConfirmed(long, source: .init(meetingID: UUID(), track: .master, start: 0, end: 20),
                name: "甲", owner: owner, observation: XCTUnwrap(observation), consent: true)
        }
        let loaded = try EncryptedVoiceprintStore(directory: dir, keys: OriginalTestKey()).load()
        let clips = try XCTUnwrap(loaded.first?.originals)
        XCTAssertEqual(clips.reduce(0) { $0 + $1.frames }, 300 * 16000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("Originals").path).count, clips.count)
    }

    func testPurgingOneMeetingDoesNotRemoveAnotherMeetingsVoiceOrUnknownSources() async throws {
        let dir = try directory(), store = VoiceprintTestStore()
        let otherID = UUID()
        let other = VoiceSampleSource(meetingID: otherID, track: .master, start: 0, end: 8)
        let originalStore = VoiceOriginalStore(directory: dir)
        let lib = LocalVoiceprintLibrary(store: store, extractor: OriginalExtractor(), enabled: true,
                                         retainOriginals: true, originalStore: originalStore)
        try await lib.enroll(name: "甲", samples: pcm, consent: true, source: source)
        var people = store.load()
        let owner = try XCTUnwrap(people.first?.id)
        let additional = try originalStore.seal(pcm, owner: owner, source: other, quality: 1)
        people[0].originals?.append(additional)
        let meeting = MeetingRecord(id: meetingID, title: "", mode: .offline, state: .ready, startedAt: .now, endedAt: .now)
        func service() -> VoicePreservation {
            let copy = LocalVoiceprintLibrary(store: store, extractor: OriginalExtractor(), enabled: true,
                                               retainOriginals: true, originalStore: originalStore)
            return VoicePreservation(library: copy, reader: .init(reader: VoiceprintTestReader([])),
                settings: AppSettingsStore(defaults: UserDefaults(suiteName: UUID().uuidString)!))
        }
        try store.save(people)
        let first = service()
        let pending = try await first.inspect(meeting)
        XCTAssertEqual(pending.blocked, ["甲"])
        do {
            try await first.library.stageVoiceRemoval(meetingID: meetingID, expecting: pending.libraryRevision)
            XCTFail("Cannot discard unrelated audio")
        } catch VoiceprintError.manualDependency {}
        people[0].additionalEmbeddings = [people[0].embedding, people[0].embedding]
        for sample in [other, nil] as [VoiceSampleSource?] {
            people[0].records?.append(.init(id: UUID(), source: sample, learned: .now, seconds: 8,
                                            verifierID: nil, verification: nil))
        }
        try store.save(people)
        let second = service()
        let impact = try await second.inspect(meeting)
        XCTAssertTrue(impact.blocked.isEmpty)
        XCTAssertEqual(impact.remainingVoices, ["甲"])
        XCTAssertEqual(impact.missingSources, 1)
        try await second.library.stageVoiceRemoval(meetingID: meetingID, expecting: impact.libraryRevision)
        try await second.library.finishVoiceRemoval(meetingID: meetingID, committed: true)
        XCTAssertEqual(store.load().first?.records?.map(\.source), [other, nil])
        XCTAssertEqual(store.load().first?.originals?.map(\.id), [additional.id])
        XCTAssertEqual(try originalStore.read(additional, owner: owner), pcm)
    }

    func testOnlyAudioRemovalStagesAllTracksAndCanRestore() async throws {
        let dir = try directory(), files = MeetingFileStore(rootURL: dir)
        let folder = dir.appendingPathComponent(meetingID.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = ["segment-0001.caf", "microphone-segment-0001.caf", "system-segment-0001.caf"] +
            AudioTrack.allCases.map(\.manifestFileName)
        for file in audio + ["screenshot.png"] { try Data([3]).write(to: folder.appendingPathComponent(file)) }
        let first = try await files.stageRemoval(of: meetingID, audioOnly: true)
        let stage = try XCTUnwrap(first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["screenshot.png"])
        try await files.restoreRemoval(stage)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, audio.count + 1)
        let second = try await files.stageRemoval(of: meetingID, audioOnly: true)
        try await files.finishRemoval(XCTUnwrap(second))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["screenshot.png"])
    }
}
