import Foundation

/// A suggested name never qualifies as a confirmed transcript label.
enum VoiceLearning {
    static func eligibleSource(_ source: VoiceSampleSource, profiles: [VoiceprintProfileSummary]) -> Bool {
        guard !source.meetingKey.isEmpty, source.startMS >= 0, source.endMS > source.startMS,
              (5500...20000).contains(source.endMS - source.startMS) else { return false }
        return !profiles.contains { person in
            person.samples.contains { sample in
                guard let s = sample.source, s.meetingKey == source.meetingKey else { return false }
                // Different tracks may contain the same utterance.
                return min(s.endMS,source.endMS) - max(s.startMS,source.startMS) > -1000
            }
        }
    }

    static func automatic(_ observation: VoiceObservation, speech: Double,
                          source: VoiceSampleSource, label: String?,
                          profiles: [VoiceprintProfileSummary]) -> UUID? {
        guard let label, !label.isEmpty, let direct = observation.direct, !direct.groupSupported,
              observation.revision == direct.revision, speech.isFinite, speech >= 6,
              speech * 1000 >= 0.80 * Double(source.endMS - source.startMS),
              eligibleSource(source, profiles: profiles),
              let person = profiles.first(where: { $0.id == direct.profileID }),
              person.name == label, direct.name == label, person.samples.contains(where: { !$0.manual && !$0.reserve && $0.enhanced && $0.source != nil }),
              Set(observation.scores.map(\.id)) == Set(profiles.map(\.id)),
              let own = observation.scores.first(where: { $0.id == direct.profileID }),
              let verifier = own.secondary, own.primary >= 0.65, verifier >= 0.58 else { return nil }
        for rival in observation.scores where rival.id != direct.profileID {
            guard let other = rival.secondary, own.primary - rival.primary >= 0.12,
                  verifier - other >= 0.12 else { return nil }
        }
        let candidate = VoiceSampleInfo(id: UUID(), source: source, learned: .now, enhanced: true,
                                        seconds: speech, quality: observation.quality)
        guard VoiceSampleBank.admits(candidate, to: person.samples) else { return nil }
        return person.id
    }
}

struct VoiceQuestion: Identifiable, Sendable {
    let turn: TranscriptDisplayTurn
    let source: VoiceSampleSource
    let label: String?
    let speaker: String
    var groupCount: Int = 0
    // Group the queue by person but validate each clip against its raw speaker.
    var rosterID: String? = nil
    var id: UUID { turn.id }
    var groupKey: String { ProjectHash.key("voice-ask-group",source.meetingKey,rosterID ?? speaker) }
    var key: String {
        ProjectHash.key("voice-ask",source.meetingKey,source.track.rawValue,
                        String(source.startMS),String(source.endMS))
    }
}

struct VoiceAnswerCard: Identifiable, Sendable {
    let question: VoiceQuestion
    let suggestion: UUID?
    let alternatives: [UUID]
    let verified: VerifiedVoiceAddition?
    let rank: Float
    var reviewHint: UUID? = nil
    var id: UUID { question.id }
}

// Short-lived evidence for atomic enrollment. Never archived in the prompt history.
struct VerifiedVoiceAddition: Sendable {
    let label: String
    let source: VoiceSampleSource
    let observation: VoiceObservation
    let speech: Double
    var independentOf: UUID? = nil
}

/// A listening prompt, never an extra vote. Keep only the source and digest of
/// the disputed clip after a scan. The other two already qualified separately.
struct VoiceSupplementCheck: Sendable {
    let disputed: VoiceAnswerCard
    let digest: Data
    let retained: [VoiceAnswerCard]
    let replacement: VoiceAnswerCard?
}

extension VoiceLearning {
    struct Probe: Sendable {
        let card: VoiceAnswerCard
        let observation: VoiceObservation
        let digest: Data
    }

    /// Compare independent clips of a single labelled person on one track.
    /// Both models must agree on the same isolated clip. These margins only
    /// affect review order, never eligibility for automatic enrollment.
    static func supplementChecks(_ probes: [Probe]) -> [VoiceSupplementCheck] {
        struct Group: Hashable {
            let key: String
            let track: AudioTrack
        }
        let groups = Dictionary(grouping: probes) {
            Group(key: $0.card.question.groupKey, track: $0.card.question.source.track)
        }
        func separate(_ a: Probe, _ b: Probe) -> Bool {
            let x = a.card.question.source, y = b.card.question.source
            return a.card.id != b.card.id && a.digest != b.digest &&
                max(x.startMS, y.startMS) - min(x.endMS, y.endMS) >= 1000
        }
        func scores(_ a: Probe, _ b: Probe) -> (Float, Float)? {
            let x = a.observation, y = b.observation
            guard let v = x.secondary, let w = y.secondary, !v.isEmpty, v.count == w.count,
                  !x.primary.isEmpty, x.primary.count == y.primary.count else { return nil }
            return (VoiceprintQuality.similarity(x.primary, y.primary), VoiceprintQuality.similarity(v, w))
        }
        var checks: [VoiceSupplementCheck] = []
        for group in groups.values where group.count >= 3 {
            guard let first = group.first, let label = first.card.question.label,
                  group.allSatisfy({ $0.card.question.label == label &&
                      $0.observation.revision == first.observation.revision }) else { continue }
            var trio = [Probe]()
            for p in group where trio.allSatisfy({ separate($0, p) }) {
                trio.append(p)
                if trio.count == 3 { break }
            }
            guard trio.count == 3 else { continue }
            for i in trio.indices {
                let suspect = trio[i], a = trio[(i+1) % 3], b = trio[(i+2) % 3]
                guard let person = a.card.verified?.observation.direct?.profileID,
                      b.card.verified?.observation.direct?.profileID == person,
                      let (p, v) = scores(a, b), p >= 0.65, v >= 0.58,
                      let (p1, v1) = scores(a, suspect), let (p2, v2) = scores(b, suspect),
                      max(p1, p2) < 0.65, max(v1, v2) < 0.58,
                      p - max(p1, p2) >= 0.12, v - max(v1, v2) >= 0.12 else { continue }
                let replacement = group.first { item in
                    item.card.verified?.observation.direct?.profileID == person &&
                    trio.allSatisfy { separate(item, $0) } &&
                    [a, b].allSatisfy {
                        guard let (x, y) = scores(item, $0) else { return false }
                        return x >= 0.65 && y >= 0.58
                    }
                }
                let review = VoiceAnswerCard(question: suspect.card.question, suggestion: nil,
                    alternatives: [], verified: nil, rank: suspect.card.rank)
                checks.append(.init(disputed: review, digest: suspect.digest,
                                    retained: [a.card, b.card], replacement: replacement?.card))
                break
            }
        }
        return checks.sorted { $0.disputed.question.key < $1.disputed.question.key }
    }

    static func plan(groups: [VoiceGroup], meeting: UUID, online: Bool, names: [String:String],
                     profiles: [VoiceprintProfileSummary]) -> [VoiceQuestion] {
        var list = [VoiceQuestion]()
        for group in groups.prefix(24) where group.priorLabel == nil || names[group.id] != nil {
            let label = names[group.id]
            if let label, profiles.contains(where: {
                $0.name == label && $0.samples.filter { !$0.manual }.count >= VoiceSampleBank.archiveLimit &&
                    $0.samples.filter(\.manual).count >= 5
            }) { continue }
            for turn in group.windows where turn.attributionStatus == .attributed ||
                (label != nil && turn.attributionStatus == .manuallyAssigned) {
                let track: AudioTrack = !online ? .master :
                    turn.source == .microphone ? .microphone : turn.source == .system ? .system : .master
                let src = VoiceSampleSource(meetingID: meeting, track: track, start: turn.startTime, end: turn.endTime)
                guard eligibleSource(src,profiles: profiles) else { continue }
                list.append(.init(turn: turn, source: src, label: label, speaker: turn.speakerID ?? group.id,
                                  groupCount: group.count, rosterID: group.id))
            }
        }
        return list
    }

    /// Rotate through speakers so a long monologue cannot fill the queue.
    static func rounds(_ questions: [VoiceQuestion], limit: Int = 48, perSpeaker: Int = 12) -> [VoiceQuestion] {
        var order = [String]()
        var bySpeaker = [String:[VoiceQuestion]]()
        for q in questions {
            if bySpeaker[q.groupKey] == nil { order.append(q.groupKey) }
            bySpeaker[q.groupKey,default: []].append(q)
        }
        var result = [VoiceQuestion]()
        for i in 0..<max(0,perSpeaker) {
            for key in order {
                guard let items = bySpeaker[key], items.indices.contains(i) else { continue }
                if result.count >= limit { return result }
                result.append(items[i])
            }
        }
        return result
    }

    static func card(_ q: VoiceQuestion, observation: VoiceObservation,
                     profiles: [VoiceprintProfileSummary]) -> VoiceAnswerCard {
        let direct = observation.direct?.profileID
        let auto = automatic(observation, speech: observation.speechSeconds, source: q.source,
                             label: q.label, profiles: profiles)
        let evidence = auto.flatMap { _ in q.label.map { label in
            VerifiedVoiceAddition(label: label, source: q.source, observation: observation,
                                  speech: observation.speechSeconds)
        }}
        let peak = observation.scores.map { 0.35 * $0.primary + 0.65 * ($0.secondary ?? 0) }.max() ?? 0
        var benefit: Float = 0
        if let auto, let person = profiles.first(where: { $0.id == auto }) {
            let current = person.samples.filter { !$0.manual && !$0.reserve }.compactMap(\.source)
            let clip = VoiceSampleInfo(id: q.id, source: q.source, learned: .now, enhanced: true,
                                       seconds: observation.speechSeconds, quality: observation.quality)
            benefit = Float(VoiceSampleBank.merit(clip, meetings: Set(current.map(\.meetingKey)),
                                                 tracks: Set(current.map(\.track))))
        }
        // A conflicting label or a very close pair gets a listening prompt, never a silent vote.
        let conflict = q.label != nil && observation.direct != nil && q.label != observation.direct?.name
        let priority: Float = auto != nil ? 4 : conflict ? 3 : !observation.reviewAlternatives.isEmpty ? 2 : direct != nil ? 1 : 0
        return .init(question: q, suggestion: direct, alternatives: observation.reviewAlternatives,
                     verified: evidence, rank: priority + peak + benefit)
    }

    static func shortlist(_ cards: [VoiceAnswerCard]) -> [VoiceAnswerCard] {
        let ordered = cards.sorted {
            if $0.rank == $1.rank { return $0.question.source.startMS < $1.question.source.startMS }
            return $0.rank > $1.rank
        }
        var counts = [String:Int]()
        return ordered.filter { item in
            let key = item.question.groupKey
            guard counts[key,default: 0] < 3 else { return false }
            counts[key,default: 0] += 1
            return true
        }
    }
}
