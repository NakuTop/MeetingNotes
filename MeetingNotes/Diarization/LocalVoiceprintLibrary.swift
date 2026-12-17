import CryptoKit
import Foundation

enum VoiceprintError: Error, Equatable, Sendable {
    case inconsistent, sampleLimit, disabled, consentRequired, invalidName, poorAudio, multipleSpeakers
    case duplicateSample, ownedByAnother, competingVoice, verificationMismatch
    case legacyNeedsAnother, legacySameClip, legacyMismatch, legacyWeak
    case manualLimit, manualDependency
    case invalidEmbedding, incompatibleModel, staleOperation, storageUnavailable, libraryFull, duplicateName
}

struct VoiceprintEmbedding: Sendable {
    // Explicit model/feature-space identity, never compared across SDK models.
    static let currentModelID = "FluidAudio-0.13.2-offline-wespeaker-256"
    let values: [Float]
    var modelID = currentModelID
    let speechSeconds: Double
    static let verifierID = "ReDimNet2Plus-lab260-8c27e71-6s-192-v1"
    var verification: [Float]? = nil
}

protocol VoiceprintExtracting: Sendable {
    func extractVoiceprint(samples: [Float]) async throws -> VoiceprintEmbedding
    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding?
    func verifyPhraseWindow(_ samples: [Float]) async throws -> [Float]?
}

extension VoiceprintExtracting {
    func verifyPhraseWindow(_ samples: [Float]) async throws -> [Float]? {
        try await extractVoiceprint(samples: samples).verification
    }

    // Opt in explicitly. An enrollment-only adapter must never be asked to
    // stretch short audio into a normal voiceprint.
    func extractForGrouping(samples: [Float]) async throws -> VoiceprintEmbedding? { nil }
}

struct LocalVoiceprintProfile: Codable, Sendable, Identifiable {
    let id: UUID
    let name: String
    var modelID: String
    var embedding: [Float]
    var speechSeconds: Double
    let createdAt: Date
    var records: [VoiceSampleRecord]? = nil
    var additionalEmbeddings: [[Float]]? = nil
    // Separate from the enrollment vectors used for automatic identification.
    var reviewClips: [ManualVoiceClip]? = nil
    var originals: [VoiceOriginal]? = nil
}

struct VoiceprintProfileSummary: Identifiable, Sendable, Equatable {
    let id: UUID
    let name: String
    var sampleCount: Int = 1
    var activeCount: Int { sampleCount - samples.filter { $0.manual || $0.reserve }.count }
    var samples: [VoiceSampleInfo] = []
    var originals: [VoiceSampleInfo] = []
}

struct VoiceprintSuggestion: Sendable, Equatable {
    let profileID: UUID
    let name: String
    let similarity: Float
    let revision: UUID
    var verificationSimilarity: Float? = nil
    var needsListening = false
    var groupSupported = false
    var independentAnchor = false
}

protocol VoiceprintStoring: Sendable {
    func load() throws -> [LocalVoiceprintProfile]
    func save(_ profiles: [LocalVoiceprintProfile]) throws
}

enum VoiceprintQuality {
    static func normalized(_ values: [Float], dimensions: Int = 256) throws -> [Float] {
        guard values.count == dimensions, values.allSatisfy(\.isFinite) else { throw VoiceprintError.invalidEmbedding }
        let norm = sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) })
        guard norm.isFinite, norm > 0.000001 else { throw VoiceprintError.invalidEmbedding }
        return values.map { Float(Double($0) / norm) }
    }

    @discardableResult
    static func digest(_ samples: [Float]) -> Data {
        samples.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
    }

    @discardableResult
    static func validate(samples: [Float]) throws -> Double {
        guard (80_000...320_000).contains(samples.count) else { throw VoiceprintError.poorAudio }
        return try signalQuality(samples)
    }

    static func shortSignal(_ samples: [Float]) throws -> Double {
        guard (16_000..<80_000).contains(samples.count) else { throw VoiceprintError.poorAudio }
        return try signalQuality(samples)
    }

    private static func signalQuality(_ samples: [Float]) throws -> Double {
        guard samples.allSatisfy(\.isFinite) else { throw VoiceprintError.poorAudio }
        let rms = sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
        let clipped = Double(samples.lazy.filter { abs($0) >= 0.999 }.count) / Double(samples.count)
        guard rms >= 0.005, clipped < 0.01 else { throw VoiceprintError.poorAudio }
        // Saturate early: increasing gain beyond a usable level is not a reward.
        return 0.5 * min(1, rms / 0.025) + 0.5 * (1 - clipped / 0.01)
    }

    static func quality(signal: Double, speech: Double, frames: Int) -> Double {
        let coverage = min(1, speech * 16_000 / Double(frames))
        return 0.6 * signal + 0.4 * coverage
    }

    static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }
}

actor LocalVoiceprintLibrary {
    private let store: any VoiceprintStoring
    private let extractor: any VoiceprintExtracting
    private var enabled: Bool
    private let originals: VoiceOriginalStore?
    private var retainOriginals: Bool
    private var forgottenMeetings = Set<String>()
    private var purgeInProgress: (id: UUID, old: [LocalVoiceprintProfile])?
    private var profiles: [LocalVoiceprintProfile]?
    // A legacy reference has no ReDimNet vector. Weak primary evidence
    // needs two separately confirmed clips, never one unverified link.
    private struct LegacyCheck {
        let profile: UUID
        let source: VoiceSampleSource
        let verification: [Float]
        let deadline: ContinuousClock.Instant
    }
    private var pending: LegacyCheck?
    private var matchingCache: (excluded: UUID?, profiles: [LocalVoiceprintProfile])?
    private var revision = UUID() {
        didSet {
            pending = nil
            matchingCache = nil
            Task { @MainActor in NotificationCenter.default.post(name: .meetingVoiceLibraryChanged, object: nil) }
        }
    }
    private var undo: (UUID, [LocalVoiceprintProfile])?

    private var lastEnablementRequest: UInt64 = 0

    init(store: any VoiceprintStoring, extractor: any VoiceprintExtracting, enabled: Bool = false,
         retainOriginals: Bool = false, originalStore: VoiceOriginalStore? = nil) {
        self.originals = originalStore ?? (store as? EncryptedVoiceprintStore).map { VoiceOriginalStore(directory: $0.directory) }
        self.retainOriginals = retainOriginals
        self.store = store
        self.extractor = extractor
        self.enabled = enabled
    }

    func setEnabled(_ value: Bool, request: UInt64? = nil) {
        if let request {
            guard request > lastEnablementRequest else { return }
            lastEnablementRequest = request
        }
        enabled = value
        undo = nil
        revision = UUID() // invalidate pending work/suggestions even after re-enabling
    }

    func setRetention(_ allowed: Bool) {
        guard retainOriginals != allowed else { return }
        retainOriginals = allowed
        revision = UUID()
        undo = nil
    }

    func currentRevision() -> UUID { revision }

    func summaries() throws -> [VoiceprintProfileSummary] {
        try loadedProfiles().map { profile in
            var regular = (profile.records ?? []).map(\.info)
            let active = Set(VoiceSampleBank(regular).indices)
            for i in regular.indices { regular[i].reserve = !active.contains(i) }
            let manual = (profile.reviewClips ?? []).map {
                VoiceSampleInfo(id: $0.id,source: $0.source,learned: $0.learned,enhanced: true,manual: true)
            }
            return .init(id: profile.id,name: profile.name,sampleCount: regular.count + manual.count,
                         samples: regular + manual, originals: (profile.originals ?? []).map(\.info))
        }
    }

    func enroll(name: String, samples: [Float], consent: Bool, source: VoiceSampleSource? = nil) async throws {
        try await learn(name: name, samples: samples, consent: consent, source: source)
    }

    func supplement(id: UUID, samples: [Float], consent: Bool, source: VoiceSampleSource? = nil) async throws {
        guard consent else { throw VoiceprintError.consentRequired }
        guard enabled else { throw VoiceprintError.disabled }
        guard let profile = try loadedProfiles().first(where: { $0.id == id }) else { throw VoiceprintError.staleOperation }
        try await learn(name: profile.name, samples: samples, consent: consent, source: source, addingTo: id)
    }

    // Correcting is an explicit, consented operation. The old source is
    // detached only in the same successful encrypted write as the new one.
    @discardableResult
    func learn(name: String, samples: [Float], consent: Bool, source: VoiceSampleSource?,
               addingTo: UUID? = nil, correcting: Bool = false, expecting: UUID? = nil,
               offerManual: Bool = false) async throws -> UUID {
        try Task.checkCancellation()
        if let expecting, expecting != revision { throw VoiceprintError.staleOperation }
        guard enabled else { throw VoiceprintError.disabled }
        guard consent else { throw VoiceprintError.consentRequired }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw VoiceprintError.invalidName
        }
        let signal = try VoiceprintQuality.validate(samples: samples)
        var all = try loadedProfiles()
        let target = all.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        if !correcting && target?.id != addingTo { throw VoiceprintError.duplicateName }
        if let source {
            guard !forgottenMeetings.contains(source.meetingKey) else { throw VoiceprintError.staleOperation }
            for i in all.indices.reversed() {
                if all[i].id != target?.id, all[i].originals?.contains(where: { $0.source.overlaps(source) }) == true {
                    guard correcting else { throw VoiceprintError.ownedByAnother }
                    all[i].originals?.removeAll { $0.source.overlaps(source) }
                }
                if all[i].reviewClips?.contains(where: { $0.source.sameClip(as: source) }) == true {
                    throw all[i].id == target?.id ? VoiceprintError.duplicateSample : VoiceprintError.ownedByAnother
                }
                let hits = (all[i].records ?? []).indices.filter {
                    all[i].records?[$0].source?.sameClip(as: source) == true
                }
                guard !hits.isEmpty else { continue }
                if all[i].id == target?.id {
                    // Only an exact legacy replay can fill a missing verifier.
                    if hits.count == 1, let hit = hits.first, let record = all[i].records?[hit],
                       record.verification == nil, record.source == source { continue }
                    throw VoiceprintError.duplicateSample
                }
                guard correcting else { throw VoiceprintError.ownedByAnother }
                if hits.count == all[i].vectors.count {
                    guard (all[i].reviewClips ?? []).isEmpty, (all[i].originals ?? []).isEmpty else { throw VoiceprintError.manualDependency }
                    all.remove(at: i)
                }
                else { for j in hits.reversed() { all[i].removeSample(at: j) } }
            }
        }
        if target == nil && all.count >= 64 { throw VoiceprintError.libraryFull }
        let token = revision
        let result = try await extractor.extractVoiceprint(samples: samples)
        try Task.checkCancellation()
        guard enabled, token == revision else { throw VoiceprintError.staleOperation }
        guard result.modelID == VoiceprintEmbedding.currentModelID,
              result.speechSeconds.isFinite, result.speechSeconds >= 4 else { throw VoiceprintError.incompatibleModel }
        let vector = try VoiceprintQuality.normalized(result.values)
        let verification = try result.verification.map { try VoiceprintQuality.normalized($0, dimensions: 192) }
        let record = VoiceSampleRecord(id: UUID(), source: source, learned: .now, seconds: result.speechSeconds,
            verifierID: verification == nil ? nil : VoiceprintEmbedding.verifierID, verification: verification,
            quality: VoiceprintQuality.quality(signal: signal, speech: result.speechSeconds, frames: samples.count))
        if let target, let index = all.firstIndex(where: { $0.id == target.id }) {
            guard target.modelID == result.modelID else { throw VoiceprintError.incompatibleModel }
            let previousVectors = try target.vectors.map { try VoiceprintQuality.normalized($0) }
            if let i = previousVectors.firstIndex(where: { VoiceprintQuality.similarity(vector, $0) >= 0.99999 }) {
                // Re-selecting the original 1.4 clip can supply the missing
                // verifier without consuming another slot or replacing audio.
                guard let source, verification != nil, target.records?[i].verification == nil,
                      target.records?[i].source == nil || target.records?[i].source == source else {
                    throw VoiceprintError.duplicateSample
                }
                guard !all.contains(where: { p in p.id != target.id && p.vectors.contains {
                    VoiceprintQuality.similarity(vector, $0) >= 0.99999
                } }) else { throw VoiceprintError.competingVoice }
                var records = target.records ?? []
                guard records.indices.contains(i) else { throw VoiceprintError.staleOperation }
                let old = records[i]
                records[i] = .init(id: old.id, source: source, learned: old.learned, seconds: record.seconds,
                                   verifierID: record.verifierID, verification: verification, quality: record.quality)
                all[index].records = records
                return try commitLearning(all, name: name, samples: samples, record: record)
            }
            if let source, target.records?.contains(where: { $0.source == source }) == true {
                throw VoiceprintError.duplicateSample
            }
            // Only an explicit user flow can ask for this second choice.
            // Quality, ownership, duplicate and model errors never create an offer.
            func rejected(_ reason: VoiceprintError) -> any Error {
                guard offerManual, let source, let verification, source.startMS >= 0,
                      source.endMS > source.startMS, !source.meetingKey.isEmpty,
                      (source.endMS - source.startMS) >= 5000 else { return reason }
                guard (target.reviewClips ?? []).count < 5 else { return VoiceprintError.manualLimit }
                let clip = ManualVoiceClip(id: UUID(),source: source,learned: .now,
                    primary: vector,secondary: verification)
                return ManualVoiceOffer(id: clip.id,profile: target.id,name: target.name,revision: token,
                                        clip: clip,reason: reason)
            }
            guard VoiceSampleBank.admits(record.info, to: (target.records ?? []).map(\.info)) else {
                throw rejected(.sampleLimit)
            }
            let active = target.matchingSet
            let own = try VoiceEvidenceScore(profile: active, primary: vector, verification: verification)
            let rivals = all.filter { $0.id != target.id && $0.modelID == result.modelID }
            let others = try rivals.map { try VoiceEvidenceScore(profile: $0.matchingSet, primary: vector, verification: verification) }
            let otherPeak = try rivals.flatMap(\.vectors).map {
                VoiceprintQuality.similarity(vector, try VoiceprintQuality.normalized($0))
            }.max() ?? -1
            let previous = VoiceprintQuality.similarity(vector, try VoiceprintQuality.normalized(active.embedding))
            if let secondary = own.secondary {
                let strong = previous >= 0.74 && previous - otherPeak >= 0.08 && secondary >= 0.65 &&
                    secondary - (others.compactMap(\.secondary).max() ?? -1) >= 0.10
                guard strong || (own.supports(.confirmedSample, against: others) && otherPeak < 0.80) else {
                    if secondary < 0.55 { throw rejected(.verificationMismatch) }
                    if own.primary < 0.38 { throw rejected(.inconsistent) }
                    throw rejected(.competingVoice)
                }
            } else if previous >= 0.74 {
                guard previous - otherPeak >= 0.08, (others.compactMap(\.secondary).max() ?? -1) < 0.70 else {
                    throw rejected(.competingVoice)
                }
            } else if let source, let verification {
                guard own.primary >= 0.38 else { throw rejected(.legacyWeak) }
                guard own.primary - otherPeak >= 0.08, (others.compactMap(\.secondary).max() ?? -1) < 0.55 else {
                    throw rejected(.competingVoice)
                }
                do { try checkLegacyPair(target.id, source: source, verification: verification) }
                catch VoiceprintError.legacyMismatch { throw rejected(.legacyMismatch) }
            } else { throw VoiceprintError.inconsistent }
            all[index].additionalEmbeddings = (target.additionalEmbeddings ?? []) + [vector]
            all[index].records?.append(record)
        } else {
            all.append(.init(id: UUID(), name: name, modelID: result.modelID, embedding: vector,
                             speechSeconds: result.speechSeconds, createdAt: .now, records: [record]))
        }
        return try commitLearning(all, name: name, samples: samples, record: record)
    }

    func independentEvidence(_ observation: VoiceObservation, id: UUID, excluding meeting: UUID) throws -> Bool {
        guard enabled, revision == observation.revision else { throw VoiceprintError.staleOperation }
        return try VoiceEnvironment.independent(observation, id: id, profiles: loadedProfiles().map(\.recognitionView), excluding: meeting)
    }

    // Only append unambiguous, already named samples. One encrypted write and one undo.
    func addVerified(_ additions: [VerifiedVoiceAddition], consent: Bool, audio: [[Float]] = []) throws -> UUID {
        try Task.checkCancellation()
        guard consent else { throw VoiceprintError.consentRequired }
        guard enabled else { throw VoiceprintError.disabled }
        guard !additions.isEmpty, additions.count <= 3 else { throw VoiceprintError.inconsistent }
        let profiles = try summaries()
        var all = try loadedProfiles()
        var seen = Set<UUID>()
        var sources = [VoiceSampleSource]()
        var owners = [Int]()
        guard audio.isEmpty || (retainOriginals && audio.count == additions.count) else { throw VoiceprintError.staleOperation }
        for item in additions {
            let o = item.observation
            guard revision == o.revision else { throw VoiceprintError.staleOperation }
            guard let id = VoiceLearning.automatic(o, speech: item.speech, source: item.source,
                    label: item.label, profiles: profiles), seen.insert(id).inserted,
                  let i = all.firstIndex(where: { $0.id == id }),
                  all[i].modelID == VoiceprintEmbedding.currentModelID,
                  let verification = o.secondary, item.speech == o.speechSeconds else {
                throw VoiceprintError.competingVoice
            }
            if let excluded = item.independentOf {
                guard item.source.meetingKey == ProjectHash.key("voice-source", excluded.uuidString),
                      try independentEvidence(o, id: id, excluding: excluded) else {
                    throw VoiceprintError.competingVoice
                }
            }
            guard !sources.contains(where: { other in
                other.meetingKey == item.source.meetingKey &&
                min(other.endMS,item.source.endMS) - max(other.startMS,item.source.startMS) > -1000
            }) else { throw VoiceprintError.duplicateSample }
            let primary = try VoiceprintQuality.normalized(o.primary)
            let second = try VoiceprintQuality.normalized(verification, dimensions: 192)
            let scores = try all.map { try VoiceEvidenceScore(profile: $0.matchingSet, primary: primary, verification: second) }
            guard Self.directMatch(candidates: all,scores: scores,token: revision)?.profileID == id,
                  scores[i].supports(.confirmedSample, against: scores.filter { $0.id != id }) else {
                throw VoiceprintError.competingVoice
            }
            for p in all {
                for vector in p.vectors {
                    let cosine = VoiceprintQuality.similarity(primary, try VoiceprintQuality.normalized(vector))
                    if cosine >= 0.99999 { throw VoiceprintError.duplicateSample }
                    if p.id != id && cosine >= 0.80 { throw VoiceprintError.competingVoice }
                }
            }
            all[i].additionalEmbeddings = (all[i].additionalEmbeddings ?? []) + [primary]
            all[i].records?.append(.init(id: UUID(),source: item.source,learned: .now,
                seconds: item.speech,verifierID: VoiceprintEmbedding.verifierID,verification: second,quality: o.quality))
            sources.append(item.source)
            owners.append(i)
        }
        try Task.checkCancellation()
        var created = [VoiceOriginal]()
        do {
            for j in audio.indices {
                let observation = additions[j].observation
                guard observation.audioDigest == VoiceprintQuality.digest(audio[j]) else { throw VoiceprintError.staleOperation }
                if try retain(audio[j], source: sources[j], quality: observation.quality ?? 0, in: &all[owners[j]]),
                   let fresh = all[owners[j]].originals?.last { created.append(fresh) }
            }
            try Task.checkCancellation()
            return try commit(all)
        } catch {
            originals?.discard(created)
            throw error
        }
    }

    private func commit(_ updated: [LocalVoiceprintProfile]) throws -> UUID {
        let previous = try loadedProfiles()
        try persist(updated)
        revision = UUID()
        // Never resurrect cryptographically erased audio on undo.
        let retained = Set(updated.flatMap { ($0.originals ?? []).map(\.id) })
        undo = (revision, previous.map { p in
            var copy = p
            copy.originals?.removeAll { !retained.contains($0.id) }
            return copy
        })
        return revision
    }

    func removeSample(profile: UUID, sample: UUID) throws -> UUID {
        var all = try loadedProfiles()
        guard let i = all.firstIndex(where: { $0.id == profile }) else { throw VoiceprintError.staleOperation }
        if let j = all[i].reviewClips?.firstIndex(where: { $0.id == sample }) {
            all[i].reviewClips?.remove(at: j)
            return try commit(all)
        }
        guard let j = all[i].records?.firstIndex(where: { $0.id == sample }) else { throw VoiceprintError.staleOperation }
        if let source = all[i].records?[j].source { all[i].originals?.removeAll { $0.source.overlaps(source) } }
        if all[i].vectors.count == 1 {
            guard (all[i].reviewClips ?? []).isEmpty, (all[i].originals ?? []).isEmpty else { throw VoiceprintError.manualDependency }
            all.remove(at: i)
        }
        else { all[i].removeSample(at: j) }
        return try commit(all)
    }

    func undoLearning(_ token: UUID) throws {
        guard let undo, undo.0 == token, revision == token else { throw VoiceprintError.staleOperation }
        try persist(undo.1)
        self.undo = nil
        revision = UUID()
    }

    private func checkLegacyPair(_ id: UUID, source: VoiceSampleSource, verification: [Float]) throws {
        if let check = pending, check.deadline > .now, check.profile == id {
            if source.meetingKey == check.source.meetingKey &&
                min(source.endMS,check.source.endMS) > max(source.startMS,check.source.startMS) {
                throw VoiceprintError.legacySameClip
            }
            guard VoiceprintQuality.similarity(verification, check.verification) >= 0.65 else {
                pending = nil
                throw VoiceprintError.legacyMismatch
            }
            return
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        pending = .init(profile: id, source: source, verification: verification, deadline: deadline)
        Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            await self?.expire(deadline)
        }
        throw VoiceprintError.legacyNeedsAnother
    }

    private func expire(_ deadline: ContinuousClock.Instant) {
        if pending?.deadline == deadline { pending = nil }
    }

    func auditReferenceIDs(excluding meeting: UUID) throws -> Set<UUID> {
        guard enabled else { throw VoiceprintError.disabled }
        return Set(try loadedProfiles().map(\.recognitionView).compactMap { profile in
            profile.modelID == VoiceprintEmbedding.currentModelID ? profile.outside(meeting)?.id : nil
        })
    }

    func suggest(samples: [Float], excludingMeeting: UUID? = nil) async throws -> VoiceprintSuggestion? {
        try await observe(samples: samples, excludingMeeting: excludingMeeting)?.direct
    }

    /// Short turns can contribute to a group, never an individual match or
    /// a new enrolled sample. No original audio or digest leaves this pass.
    func observeForGrouping(samples: [Float], excludingMeeting: UUID) async throws -> VoiceObservation? {
        try Task.checkCancellation()
        guard enabled else { throw VoiceprintError.disabled }
        let signal = try VoiceprintQuality.shortSignal(samples)
        let candidates = try recognitionProfiles(excludingMeeting: excludingMeeting)
        guard !candidates.isEmpty else { return nil }
        let token = revision
        let result = try await extractor.extractForGrouping(samples: samples)
        try Task.checkCancellation()
        guard enabled, revision == token else { throw VoiceprintError.staleOperation }
        guard let result else { return nil }
        guard result.modelID == VoiceprintEmbedding.currentModelID else { throw VoiceprintError.incompatibleModel }
        let duration = Double(samples.count) / 16_000
        guard result.speechSeconds.isFinite, result.speechSeconds >= max(1, duration * 0.6),
              result.speechSeconds <= duration else { return nil }
        let vector = try VoiceprintQuality.normalized(result.values)
        let scores = try candidates.map { try VoiceEvidenceScore(profile: $0, primary: vector, verification: nil) }
        return VoiceObservation(revision: token, direct: nil, scores: scores, primary: vector, secondary: nil,
                                repeated: [], speechSeconds: result.speechSeconds,
                                quality: VoiceprintQuality.quality(signal: signal, speech: result.speechSeconds,
                                                                  frames: samples.count))
    }

    /// Check the entire signal. An energy-maximizing six-second window
    /// alone can hide a second speaker at either boundary.
    func observePhrases(_ samples: [Float], excluding meeting: UUID) async throws -> VoiceObservation? {
        let width = 96_000
        guard (width...320_000).contains(samples.count),
              var result = try await observe(samples: samples, excludingMeeting: meeting),
              result.secondary != nil else { return nil }
        let profiles = try recognitionProfiles(excludingMeeting: meeting)
        let last = samples.count - width
        let steps = (last + width - 1) / width
        if steps > 0 {
            for n in 0...steps {
                try Task.checkCancellation()
                let start = n * last / steps
                let window = Array(samples[start..<(start + width)])
                guard let v = try await extractor.verifyPhraseWindow(window) else { return nil }
                guard enabled, revision == result.revision else { throw VoiceprintError.staleOperation }
                let vector = try VoiceprintQuality.normalized(v, dimensions: 192)
                let scores = try profiles.map {
                    try VoiceEvidenceScore(profile: $0, primary: result.primary, verification: vector)
                }
                result.phraseWindows.append(.init(vector: vector, scores: scores))
            }
        }
        return result
    }

    func observe(samples: [Float], excludingMeeting: UUID? = nil) async throws -> VoiceObservation? {
        try Task.checkCancellation()
        guard enabled else { throw VoiceprintError.disabled }
        let signal = try VoiceprintQuality.validate(samples: samples)
        let candidates = try recognitionProfiles(excludingMeeting: excludingMeeting)
        guard !candidates.isEmpty else { return nil }
        let token = revision
        let result = try await extractor.extractVoiceprint(samples: samples)
        try Task.checkCancellation()
        guard enabled, revision == token else { throw VoiceprintError.staleOperation }
        guard result.modelID == VoiceprintEmbedding.currentModelID,
              result.speechSeconds.isFinite, result.speechSeconds >= 4 else {
            throw VoiceprintError.incompatibleModel
        }
        let vector = try VoiceprintQuality.normalized(result.values)
        let verification = try result.verification.map { try VoiceprintQuality.normalized($0, dimensions: 192) }
        let scores = try candidates.map { try VoiceEvidenceScore(profile: $0, primary: vector, verification: verification) }
        let repeated = Set(candidates.compactMap { profile -> UUID? in
            let sources = (profile.records ?? []).compactMap { record -> VoiceSampleSource? in
                guard record.verifierID == VoiceprintEmbedding.verifierID, record.verification != nil,
                      let source = record.source, !source.meetingKey.isEmpty,
                      source.startMS >= 0, source.endMS > source.startMS else { return nil }
                return source
            }
            guard sources.contains(where: { a in sources.contains { b in
                a.meetingKey != b.meetingKey || min(a.endMS,b.endMS) <= max(a.startMS,b.startMS)
            } }) else { return nil }
            return profile.id
        })
        let direct = Self.directMatch(candidates: candidates, scores: scores, token: token)
        return VoiceObservation(revision: token, direct: direct, scores: scores, primary: vector,
                                secondary: verification, repeated: repeated, speechSeconds: result.speechSeconds,
                                quality: VoiceprintQuality.quality(signal: signal, speech: result.speechSeconds,
                                                                  frames: samples.count),
                                audioDigest: retainOriginals ? VoiceprintQuality.digest(samples) : nil)
    }

    private func recognitionProfiles(excludingMeeting: UUID?) throws -> [LocalVoiceprintProfile] {
        let candidates: [LocalVoiceprintProfile]
        if let cache = matchingCache, cache.excluded == excludingMeeting {
            candidates = cache.profiles
        } else {
            let eligible = try loadedProfiles().map(\.recognitionView).compactMap { profile -> LocalVoiceprintProfile? in
                guard profile.modelID == VoiceprintEmbedding.currentModelID else { return nil }
                // Exclude first so reserves from independent meetings can become references.
                if let excludingMeeting { return profile.outside(excludingMeeting) }
                return profile
            }
            candidates = (excludingMeeting == nil ? eligible : Self.byFullName(eligible)).map(\.matchingSet)
            matchingCache = (excludingMeeting, candidates)
        }
        return candidates
    }

    /// Only for recognition outside the source meeting. Keep active voices
    /// and reserve voices under one budget per full name. Never write this
    /// projection back to the vault or use it as an enrollment destination.
    static func byFullName(_ eligible: [LocalVoiceprintProfile]) -> [LocalVoiceprintProfile] {
        var indices = [String:Int]()
        var people = [LocalVoiceprintProfile]()
        for profile in eligible {
            let key = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            if let index = indices[key] {
                guard let records = profile.records, records.count == profile.vectors.count,
                      people[index].records != nil else { continue }
                let existing = people[index].additionalEmbeddings ?? []
                people[index].additionalEmbeddings = existing + profile.vectors
                people[index].records?.append(contentsOf: records)
            } else {
                indices[key] = people.count
                people.append(profile)
            }
        }
        return people
    }

    /// Discard temporary voice vectors before returning to the view model.
    // The second network expects six seconds. Circular extension is
    // strictly for a within-meeting comparison. It supplies no additional
    // speech duration, independent votes, direct matches or bank samples.
    func phraseComparison(_ pcm: [Float], revision token: UUID) async throws -> [Float]? {
        guard enabled, token == revision else { throw VoiceprintError.staleOperation }
        guard (24_000..<80_000).contains(pcm.count) else { return nil }
        var input = pcm
        input.reserveCapacity(96_000)
        while input.count < 96_000 { input.append(contentsOf:pcm.prefix(96_000-input.count)) }
        try Task.checkCancellation()
        guard let vector = try await extractor.verifyPhraseWindow(input) else { return nil }
        try Task.checkCancellation()
        guard enabled, revision == token else { throw VoiceprintError.staleOperation }
        return try VoiceprintQuality.normalized(vector,dimensions:192)
    }

    func canSeparateVoices(excluding meeting: UUID) throws -> Bool {
        guard enabled, extractor is any VoiceBoundaryExtracting else { return false }
        return try !recognitionProfiles(excludingMeeting:meeting).isEmpty
    }

    func separationMask(_ samples: [Float], revision token: UUID) async throws -> [Int] {
        try Task.checkCancellation()
        guard enabled, revision == token else { throw VoiceprintError.staleOperation }
        guard let boundary = extractor as? any VoiceBoundaryExtracting,
              samples.allSatisfy(\.isFinite) else { throw VoiceprintError.poorAudio }
        let mask = try await boundary.separationMask(samples)
        try Task.checkCancellation()
        guard enabled, revision == token else { throw VoiceprintError.staleOperation }
        return mask
    }

    func resolveMeetingRoster(meeting: UUID, groups: [VoiceGroup], trials: [VoiceTrial],
                              votes: [UUID:VoiceprintSuggestion], pooled: [String:PreparedVoice]) throws -> [String:PreparedVoice] {
        try Task.checkCancellation()
        guard enabled, trials.allSatisfy({ $0.observation.revision == revision }) else {
            throw VoiceprintError.staleOperation
        }
        return MeetingVoiceAnalysis.analyze(groups: groups, trials: trials, matches: votes, pooled: pooled,
                                            profiles: try recognitionProfiles(excludingMeeting: meeting))
    }

    func refineMeetingRoster(meeting: UUID, groups: [VoiceGroup], trials: [VoiceTrial],
                             initial: [String:PreparedVoice],
                             continuous: [ContinuousVoiceScan]) throws -> [String:PreparedVoice] {
        try Task.checkCancellation()
        let key = ProjectHash.key("voice-source",meeting.uuidString)
        guard enabled, trials.allSatisfy({ $0.observation.revision == revision }),
              initial.values.allSatisfy({ $0.suggestion.revision == revision }),
              continuous.allSatisfy({ $0.revision == revision && $0.key == key }) else {
            throw VoiceprintError.staleOperation
        }
        return ContinuousVoiceDecision.resolve(initial, scans: continuous, groups: groups, trials: trials,
                                               profiles: try recognitionProfiles(excludingMeeting: meeting))
    }

    func pooledMatches(for meeting: UUID, turns: [TranscriptDisplayTurn], trials: [VoiceTrial]) throws -> [String:PreparedVoice] {
        guard enabled, trials.allSatisfy({ $0.observation.revision == revision }) else {
            throw VoiceprintError.staleOperation
        }
        let profiles = try recognitionProfiles(excludingMeeting: meeting)
        let windows = Dictionary(grouping: turns, by: { $0.speakerID ?? "" })
        let batches = Dictionary(grouping: trials, by: \.group)
        var matches = [String: PreparedVoice]()
        for (id, batch) in batches {
            try Task.checkCancellation()
            guard let clips = windows[id] else { continue }
            matches[id] = try PreparedVoice.pooled(clips, trials: batch, profiles: profiles)
        }
        return matches
    }

    static func directMatch(candidates: [LocalVoiceprintProfile], scores: [VoiceEvidenceScore],
                            token: UUID) -> VoiceprintSuggestion? {
        var match: VoiceprintSuggestion?
        for (profile, evidence) in zip(candidates, scores) {
            let rivals = scores.filter { $0.id != profile.id }
            let strong = evidence.strong(against: rivals)
            guard strong || evidence.supports(.candidate, against: rivals) else { continue }
            guard match == nil else { return nil }
            match = .init(profileID: profile.id, name: profile.name, similarity: evidence.primary, revision: token,
                          verificationSimilarity: evidence.secondary, needsListening: !strong)
        }
        return match
    }

    func confirmedName(for suggestion: VoiceprintSuggestion) throws -> String {
        guard enabled, suggestion.revision == revision,
              let profile = try loadedProfiles().first(where: { $0.id == suggestion.profileID }),
              profile.name == suggestion.name else { throw VoiceprintError.staleOperation }
        return profile.name
    }

    func delete(id: UUID) throws {
        // Invalidate in-flight enrollment/matching before touching storage.
        undo = nil
        revision = UUID()
        let updated = try loadedProfiles().filter { $0.id != id }
        try persist(updated)
    }

    func deleteAll() throws {
        undo = nil
        revision = UUID()
        try persist([])
    }

    private func loadedProfiles() throws -> [LocalVoiceprintProfile] {
        if let profiles { return profiles }
        var loaded = try store.load()
        guard loaded.count <= 64 else { throw VoiceprintError.storageUnavailable }
        for i in loaded.indices {
            loaded[i].migrateSamples()
            let profile = loaded[i]
            let clips = profile.originals ?? []
            guard clips.count <= 60, clips.allSatisfy({
                $0.key.count == 32 && (80_000...320_000).contains($0.frames) &&
                $0.source.startMS >= 0 && $0.source.endMS > $0.source.startMS &&
                $0.source.endMS - $0.source.startMS <= 20000 && $0.quality.isFinite
            }), clips.reduce(0, { $0 + $1.frames }) <= 300 * 16_000 else { throw VoiceprintError.storageUnavailable }
            guard (profile.additionalEmbeddings?.count ?? 0) < VoiceSampleBank.archiveLimit,
                  profile.records?.count == profile.vectors.count else { throw VoiceprintError.storageUnavailable }
            for record in profile.records ?? [] {
                guard record.seconds.isFinite, record.seconds > 0 else { throw VoiceprintError.storageUnavailable }
                if record.verifierID == VoiceprintEmbedding.verifierID {
                    guard let verification = record.verification else { throw VoiceprintError.storageUnavailable }
                    _ = try VoiceprintQuality.normalized(verification, dimensions: 192)
                }
            }
            guard (profile.reviewClips?.count ?? 0) <= 5 else { throw VoiceprintError.storageUnavailable }
            for clip in profile.reviewClips ?? [] {
                guard clip.source.startMS >= 0, clip.source.endMS > clip.source.startMS else {
                    throw VoiceprintError.storageUnavailable
                }
                _ = try VoiceprintQuality.normalized(clip.primary)
                _ = try VoiceprintQuality.normalized(clip.secondary,dimensions: 192)
            }
            for vector in [profile.embedding] + (profile.additionalEmbeddings ?? []) {
                _ = try VoiceprintQuality.normalized(vector)
            }
        }
        profiles = loaded
        return loaded
    }
}

// Read exactly the selected production timeline, bounded to 20 seconds.
// Missing/gapped input is rejected, not padded into an artificial voice sample.
struct VoiceprintClipReader: Sendable {
    let reader: any MeetingTrackAudioReading
    func forScan() -> VoiceprintClipReader { .init(reader: reader.forScan()) }
    func samples(meetingID: UUID, start: Double, end: Double, track: AudioTrack = .master) async throws -> [Float] {
        guard start.isFinite, end.isFinite, start >= 0, end - start >= 5 else { throw VoiceprintError.poorAudio }
        let output = try await readClip(meetingID: meetingID, start: start, end: min(end, start + 20), track: track)
        try VoiceprintQuality.validate(samples: output)
        return output
    }

    func readClip(meetingID: UUID, start: Double, end: Double, track: AudioTrack) async throws -> [Float] {
        guard start.isFinite, end.isFinite, start >= 0, end - start >= 0.15, end - start <= 120.01 else {
            throw VoiceprintError.poorAudio
        }
        let stop = end
        let expected = Int(((stop - start) * 16_000).rounded())
        var output: [Float] = []
        output.reserveCapacity(expected)
        var cursor = start
        let chunks = try await reader.chunks(meetingID: meetingID, track: track, intersecting: [start..<stop])
        for try await chunk in chunks {
            try Task.checkCancellation()
            guard chunk.startingAt.isFinite, chunk.startingAt >= 0 else { throw VoiceprintError.poorAudio }
            let chunkEnd = chunk.startingAt + Double(chunk.samples.count) / 16_000
            if chunkEnd <= cursor { continue }
            guard chunk.startingAt <= cursor + 1.0 / 16_000 else { throw VoiceprintError.poorAudio }
            let offset = max(0, Int(((cursor - chunk.startingAt) * 16_000).rounded()))
            let count = min(expected - output.count, chunk.samples.count - offset)
            guard offset <= chunk.samples.count, count > 0 else { throw VoiceprintError.poorAudio }
            output.append(contentsOf: chunk.samples[offset..<(offset + count)])
            cursor = start + Double(output.count) / 16_000
            if output.count == expected { break }
        }
        guard output.count == expected else { throw VoiceprintError.poorAudio }
        return output
    }
}

// Encrypted alongside the profile, never part of its centroid or automatic votes.
struct ManualVoiceClip: Codable, Sendable, Identifiable {
    let id: UUID
    let source: VoiceSampleSource
    let learned: Date
    let primary: [Float]
    let secondary: [Float]
}

struct ManualVoiceOffer: Error, Identifiable, Sendable, CustomStringConvertible {
    let id: UUID
    let profile: UUID
    let name: String
    fileprivate let revision: UUID
    fileprivate let clip: ManualVoiceClip
    let reason: VoiceprintError
    var source: VoiceSampleSource { clip.source }
    var description: String { "ManualVoiceOffer" }
    var explanation: String {
        let why = switch reason {
        case .sampleLimit: "这段未入选自动识别样本。"
        case .competingVoice: "这段声音与其他人的样本相近。"
        default: "这段声音和已有样本不一致。"
        }
        return why + "仍可记在「\(name)」名下。以后只在回听时提示，不用于自动认人。"
    }
}

extension LocalVoiceprintLibrary {
    func keepForReview(_ offer: ManualVoiceOffer, consent: Bool) throws -> UUID {
        try Task.checkCancellation()
        guard enabled else { throw VoiceprintError.disabled }
        guard consent else { throw VoiceprintError.consentRequired }
        var all = try loadedProfiles()
        guard offer.revision == revision,
              let i = all.firstIndex(where: { $0.id == offer.profile && $0.name == offer.name }),
              all[i].modelID == VoiceprintEmbedding.currentModelID else { throw VoiceprintError.staleOperation }
        guard (all[i].reviewClips?.count ?? 0) < 5 else { throw VoiceprintError.manualLimit }
        for p in all {
            let manual = p.reviewClips ?? []
            let sources = (p.records ?? []).compactMap(\.source) + manual.map(\.source)
            let duplicate = sources.contains { a in
                let b = offer.source
                return a.meetingKey == b.meetingKey && min(a.endMS,b.endMS) > max(a.startMS,b.startMS)
            }
            if duplicate { throw p.id == offer.profile ? VoiceprintError.duplicateSample : VoiceprintError.ownedByAnother }
            for vector in p.vectors + manual.map(\.primary) {
                if VoiceprintQuality.similarity(offer.clip.primary,try VoiceprintQuality.normalized(vector)) >= 0.99999 {
                    throw p.id == offer.profile ? VoiceprintError.duplicateSample : VoiceprintError.ownedByAnother
                }
            }
        }
        all[i].reviewClips = (all[i].reviewClips ?? []) + [offer.clip]
        return try commit(all)
    }

    // Called only by the interactive listening queue. A manual clip must match
    // in both feature spaces, without a direct competitor, outside its source meeting.
    func reviewHint(for o: VoiceObservation, source: VoiceSampleSource) throws -> UUID? {
        guard enabled, o.revision == revision, o.direct == nil, let verifier = o.secondary else { return nil }
        var hit: UUID?
        for p in try loadedProfiles() where p.modelID == VoiceprintEmbedding.currentModelID {
            for clip in p.reviewClips ?? [] where clip.source.meetingKey != source.meetingKey {
                let w = VoiceprintQuality.similarity(o.primary,clip.primary)
                let r = VoiceprintQuality.similarity(verifier,clip.secondary)
                guard w >= 0.72, r >= 0.72, o.scores.allSatisfy({ s in
                    s.id == p.id || (w - s.primary >= 0.08 && r - (s.secondary ?? -1) >= 0.10)
                }) else { continue }
                if let hit, hit != p.id { return nil }
                hit = p.id
            }
        }
        return hit
    }
}

// A mixed turn may contain an interruption. Never force the original recording
// through single-speaker extraction. Only propose a bounded, rechecked window.
struct VoiceExcerpt: Identifiable, Sendable {
    let id = UUID()
    let source: VoiceSampleSource
    let index: Int
    let revision: UUID

    static func windows(in original: VoiceSampleSource, meeting: UUID) -> [VoiceSampleSource] {
        let duration = original.endMS - original.startMS
        guard original.meetingKey == ProjectHash.key("voice-source", meeting.uuidString),
              (5_200...20_000).contains(duration) else { return [] }
        let width = duration >= 7_000 ? 6_000 : 5_000
        let slack = duration - width
        let offsets = [slack / 2, 0, slack, slack / 4, slack * 3 / 4]
        var starts = [Int]()
        for offset in offsets where !starts.contains(where: { abs($0 - offset) < 250 }) {
            starts.append(offset)
        }
        return starts.map { offset in
            let start = original.startMS + offset
            return VoiceSampleSource(meetingID: meeting, track: original.track,
                                     start: Double(start) / 1000, end: Double(start + width) / 1000)
        }
    }
}

extension LocalVoiceprintLibrary {
    func cleanExcerpt(samples: [Float], original: VoiceSampleSource, meeting: UUID,
                      startingAt index: Int) async throws -> VoiceExcerpt? {
        guard enabled else { throw VoiceprintError.disabled }
        let token = revision
        let options = VoiceExcerpt.windows(in: original, meeting: meeting)
        for i in options.indices where i >= index {
            try Task.checkCancellation()
            guard enabled, token == revision else { throw VoiceprintError.staleOperation }
            let source = options[i]
            let a = (source.startMS - original.startMS) * 16
            let b = (source.endMS - original.startMS) * 16
            guard 0 <= a, a < b, b <= samples.count else { continue }
            let slice = Array(samples[a..<b])
            do {
                try VoiceprintQuality.validate(samples: slice)
                let result = try await extractor.extractVoiceprint(samples: slice)
                try Task.checkCancellation()
                guard enabled, token == revision else { throw VoiceprintError.staleOperation }
                guard result.modelID == VoiceprintEmbedding.currentModelID,
                      result.speechSeconds.isFinite, result.speechSeconds >= 4,
                      let verification = result.verification else { continue }
                _ = try VoiceprintQuality.normalized(result.values)
                _ = try VoiceprintQuality.normalized(verification, dimensions: 192)
                return VoiceExcerpt(source: source, index: i, revision: token)
            } catch VoiceprintError.multipleSpeakers { continue }
            catch VoiceprintError.poorAudio { continue }
        }
        return nil
    }
}

extension VoiceSampleSource {
    func overlaps(_ other: Self) -> Bool {
        meetingKey == other.meetingKey && min(endMS, other.endMS) > max(startMS, other.startMS)
    }
}

extension LocalVoiceprintLibrary {
    // The encrypted profile file is the commit point for the clip keys. A failed
    // save destroys only the new candidate. Previous keys and files stay usable.
    private func persist(_ updated: [LocalVoiceprintProfile]) throws {
        guard purgeInProgress == nil else { throw VoiceprintError.staleOperation }
        let old = try loadedProfiles().flatMap { $0.originals ?? [] }
        let next = updated.flatMap { $0.originals ?? [] }
        let oldIDs = Set(old.map(\.id))
        let nextIDs = Set(next.map(\.id))
        do {
            try store.save(updated)
        } catch {
            originals?.discard(next.filter { !oldIDs.contains($0.id) })
            throw error
        }
        profiles = updated
        originals?.discard(old.filter { !nextIDs.contains($0.id) })
    }

    private func commitLearning(_ updated: [LocalVoiceprintProfile], name: String, samples: [Float],
                                record: VoiceSampleRecord) throws -> UUID {
        var all = updated
        if retainOriginals, record.info.enhanced, let source = record.source,
           let i = all.firstIndex(where: { $0.name == name }), let quality = record.quality,
           record.seconds >= 0.75 * Double(samples.count) / 16_000 {
            _ = try retain(samples, source: source, quality: quality, in: &all[i])
        }
        return try commit(all)
    }

    private func retain(_ samples: [Float], source: VoiceSampleSource, quality: Double,
                        in person: inout LocalVoiceprintProfile) throws -> Bool {
        guard purgeInProgress == nil else { throw VoiceprintError.staleOperation }
        guard let originals, quality >= 0.72, !forgottenMeetings.contains(source.meetingKey) else { return false }
        let old = person.originals ?? []
        guard !old.contains(where: { $0.source.overlaps(source) }) else { return false }
        let sample = VoiceSampleInfo(id: UUID(), source: source, learned: .now, enhanced: true,
                                     seconds: Double(samples.count) / 16_000, quality: quality)
        let plan = VoiceSampleBank(old.map(\.info) + [sample])
        guard plan.indices.contains(old.count) else { return false }
        let chosen = plan.indices.filter { $0 < old.count }.map { old[$0] }
        guard chosen.reduce(samples.count, { $0 + $1.frames }) <= 300 * 16_000 else { return false }
        let fresh = try originals.seal(samples, owner: person.id, source: source, quality: quality)
        person.originals = chosen + [fresh]
        return true
    }

    // A name alone is insufficient. The two feature spaces, competitors,
    // timeline and saved owner must all agree before keeping historical audio.
    func keepConfirmed(_ samples: [Float], source: VoiceSampleSource, name: String, owner: UUID,
                       observation: VoiceObservation, consent: Bool) throws -> Bool {
        guard enabled, retainOriginals, consent else { throw VoiceprintError.consentRequired }
        try Task.checkCancellation()
        guard observation.revision == revision, observation.audioDigest == VoiceprintQuality.digest(samples),
              !forgottenMeetings.contains(source.meetingKey) else {
            throw VoiceprintError.staleOperation
        }
        var all = try loadedProfiles()
        guard let i = all.firstIndex(where: { $0.id == owner && $0.name == name }),
              Set(observation.scores.map(\.id)) == Set(all.map(\.id)),
              let own = observation.scores.first(where: { $0.id == owner }),
              let secondary = own.secondary, own.primary >= 0.65, secondary >= 0.58,
              observation.direct?.profileID == owner,
              observation.speechSeconds >= 4, observation.speechSeconds * 16_000 >= Double(samples.count) * 0.75,
              own.supports(.confirmedSample, against: observation.scores.filter { $0.id != owner }),
              observation.scores.allSatisfy({ $0.id == owner ||
                (own.primary - $0.primary >= 0.12 && $0.secondary.map { secondary - $0 >= 0.12 } == true) }),
              !all.contains(where: { p in
                  p.reviewClips?.contains(where: { $0.source.overlaps(source) }) == true ||
                    (p.id != owner && ((p.records ?? []).contains { $0.source?.overlaps(source) == true } ||
                    (p.originals ?? []).contains { $0.source.overlaps(source) }))
              }) else { return false }
        guard try retain(samples, source: source, quality: observation.quality ?? 0, in: &all[i]) else { return false }
        try persist(all)
        revision = UUID()
        undo = nil
        return true
    }

    func originalAudio(_ id: UUID, source: VoiceSampleSource) throws -> [Float]? {
        guard enabled, let originals else { return nil }
        for profile in try loadedProfiles() {
            let linked = profile.records?.contains { $0.id == id && $0.source == source } == true
            if let clip = profile.originals?.first(where: { $0.source == source && (linked || $0.id == id) }) {
                return try originals.read(clip, owner: profile.id)
            }
        }
        return nil
    }

    func removeOriginal(_ id: UUID) throws {
        var all = try loadedProfiles()
        guard let i = all.firstIndex(where: { $0.originals?.contains { $0.id == id } == true }) else {
            throw VoiceprintError.staleOperation
        }
        all[i].originals?.removeAll { $0.id == id }
        try persist(all)
        revision = UUID()
        undo = nil
    }

    func rebuildOriginals(onlyOutdated: Bool) async throws -> Int {
        guard enabled, retainOriginals, let originals else { throw VoiceprintError.disabled }
        let token = revision
        var all = try loadedProfiles()
        var count = 0
        for i in all.indices {
            var clips = all[i].originals ?? []
            for j in clips.indices {
                try Task.checkCancellation()
                let clip = clips[j]
                if onlyOutdated && (clip.rebuilt?.current ??
                    (clip.primaryModel == VoiceprintEmbedding.currentModelID && clip.secondModel == VoiceprintEmbedding.verifierID)) {
                    continue
                }
                let pcm = try originals.read(clip, owner: all[i].id)
                let result = try await extractor.extractVoiceprint(samples: pcm)
                guard enabled, retainOriginals, token == revision else { throw VoiceprintError.staleOperation }
                guard result.modelID == VoiceprintEmbedding.currentModelID, let pair = result.verification,
                      result.speechSeconds.isFinite, result.speechSeconds >= 4 else { throw VoiceprintError.incompatibleModel }
                clips[j].rebuilt = .init(model: result.modelID, verifier: VoiceprintEmbedding.verifierID,
                    primary: try VoiceprintQuality.normalized(result.values),
                    secondary: try VoiceprintQuality.normalized(pair, dimensions: 192), speech: result.speechSeconds)
                count += 1
            }
            if !clips.isEmpty { all[i].originals = clips }
        }
        try Task.checkCancellation()
        if count > 0 {
            try persist(all)
            revision = UUID()
            undo = nil
        }
        return count
    }

    // Explicitly erase only attributable data. No undo may revive purged clips.
    func stageVoiceRemoval(meetingID: UUID, expecting token: UUID) throws {
        guard token == revision else { throw VoiceprintError.staleOperation }
        let key = ProjectHash.key("voice-source", meetingID.uuidString)
        var all = try loadedProfiles()
        var changed = false
        for i in all.indices.reversed() {
            let old = all[i]
            let hits = (old.records ?? []).indices.filter { old.records?[$0].source?.meetingKey == key }
            all[i].reviewClips?.removeAll { $0.source.meetingKey == key }
            all[i].originals?.removeAll { $0.source.meetingKey == key }
            if !hits.isEmpty || old.reviewClips?.count != all[i].reviewClips?.count ||
                old.originals?.count != all[i].originals?.count { changed = true }
            if hits.count == old.vectors.count {
                guard (all[i].reviewClips ?? []).isEmpty, (all[i].originals ?? []).isEmpty else {
                    throw VoiceprintError.manualDependency
                }
                all.remove(at: i)
            } else {
                for j in hits.reversed() { all[i].removeSample(at: j) }
            }
        }
        guard purgeInProgress == nil else { throw VoiceprintError.staleOperation }
        let before = try loadedProfiles()
        if changed { try store.save(all) }
        profiles = all
        purgeInProgress = (meetingID, before)
        forgottenMeetings.insert(key)
        revision = UUID()
        undo = nil
    }
}

extension LocalVoiceprintLibrary {
    func finishVoiceRemoval(meetingID: UUID, committed: Bool) throws {
        guard let staged = purgeInProgress, staged.id == meetingID else { throw VoiceprintError.staleOperation }
        if committed {
            let key = ProjectHash.key("voice-source", meetingID.uuidString)
            originals?.discard(staged.old.flatMap { ($0.originals ?? []).filter { $0.source.meetingKey == key } })
        } else {
            try store.save(staged.old)
            profiles = staged.old
            forgottenMeetings.remove(ProjectHash.key("voice-source", meetingID.uuidString))
        }
        purgeInProgress = nil
        revision = UUID()
    }
}

extension Notification.Name {
    static let meetingVoiceLibraryChanged = Notification.Name("MeetingNotes.voiceLibraryChanged")
}
