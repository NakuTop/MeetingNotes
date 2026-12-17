import Foundation

/// Exists only during one local pass. No enrollment, database or transcript writes.
struct VoiceObservation: Sendable {
    let revision: UUID
    let direct: VoiceprintSuggestion?
    let scores: [VoiceEvidenceScore]
    let primary: [Float]
    let secondary: [Float]?
    let repeated: Set<UUID>
    var speechSeconds: Double = 0
    var quality: Double? = nil
    var audioDigest: Data? = nil
    struct PhraseWindow: Sendable {
        let vector: [Float]
        let scores: [VoiceEvidenceScore]
    }
    var phraseWindows: [PhraseWindow] = []
}

struct VoiceTrial: Sendable {
    let id: UUID
    let group: String
    let source: VoiceSampleSource
    let observation: VoiceObservation
    // At most once per short-only speaker. Shared evidence, never another vote.
    var phraseCheck: VoiceObservation? = nil
}

enum VoiceConsensus {
    /// Score decisions agree across both enrollment and the non-overlapping
    /// evidence in this meeting. Only original direct votes may be witnesses.
    static func additions(_ trials: [VoiceTrial]) -> [UUID:VoiceprintSuggestion] {
        additions(trials) { a,b in
            guard let x = a.observation.secondary, let y = b.observation.secondary else { return nil }
            return (VoiceprintQuality.similarity(a.observation.primary, b.observation.primary),
                    VoiceprintQuality.similarity(x, y))
        }
    }

    private struct Partition: Hashable {
        let speaker: String
        let meeting: String
        let track: AudioTrack
    }
    private static func independent(_ a: VoiceTrial, _ b: VoiceTrial) -> Bool {
        guard a.id != b.id, a.source.startMS >= 0, b.source.startMS >= 0,
              a.source.endMS > a.source.startMS, b.source.endMS > b.source.startMS else { return false }
        let later = max(a.source.startMS,b.source.startMS)
        let earlier = min(a.source.endMS,b.source.endMS)
        return earlier >= 0 && later >= earlier && later - earlier >= 200
    }

    static func additions(_ trials: [VoiceTrial],
                          comparison: (VoiceTrial, VoiceTrial) -> (Float,Float)?) -> [UUID:VoiceprintSuggestion] {
        var result: [UUID:VoiceprintSuggestion] = [:]
        let groups = Dictionary(grouping: trials) {
            Partition(speaker: $0.group, meeting: $0.source.meetingKey, track: $0.source.track)
        }
        for (part,group) in groups {
            guard group.count >= 3, !part.speaker.isEmpty, !part.meeting.isEmpty,
                  let first = group.first, Set(group.map(\.id)).count == group.count,
                  group.allSatisfy({ $0.observation.revision == first.observation.revision }) else { continue }
            let direct = group.compactMap(\.observation.direct)
            guard direct.count >= 2, let winner = direct.first,
                  direct.allSatisfy({ $0.profileID == winner.profileID && !$0.groupSupported &&
                                      $0.revision == first.observation.revision }) else { continue }
            let id = winner.profileID
            let anchors = group.filter { trial in
                guard trial.observation.direct?.profileID == id,
                      trial.observation.repeated.contains(id),
                      let own = trial.observation.scores.first(where: { $0.id == id }),
                      let r = own.secondary, r >= 0.60, own.primary >= 0.40 else { return false }
                return trial.observation.scores.allSatisfy { other in
                    other.id == id || (r - (other.secondary ?? -1) >= 0.15 &&
                        own.primary >= other.primary - 0.06)
                }
            }
            guard anchors.count >= 2 else { continue }
            for query in group where query.observation.direct == nil {
                let observation = query.observation
                guard observation.repeated.contains(id), query.source.endMS > query.source.startMS,
                      let score = observation.scores.first(where: { $0.id == id }),
                      let r = score.secondary, r >= 0.65, score.primary >= 0.30 else { continue }
                let rivals = observation.scores.filter { $0.id != id }
                guard rivals.allSatisfy({ rival in
                    guard let other = rival.secondary else { return score.primary - rival.primary >= 0.08 }
                    // Even a clear verifier lead cannot overrule a strong primary rival.
                    return rival.primary < 0.70 && rival.primary - score.primary <= 0.25 &&
                        r - other >= 0.25 &&
                        0.35 * (score.primary - rival.primary) + 0.65 * (r - other) >= 0.15
                }) else { continue }
                let supporters = anchors.filter { anchor in
                    guard independent(query,anchor), let (w,s) = comparison(query,anchor) else { return false }
                    return w >= 0.35 && s >= 0.62
                }
                guard supporters.contains(where: { a in supporters.contains { independent(a,$0) } }) else { continue }
                result[query.id] = .init(profileID: id, name: winner.name, similarity: score.primary,
                    revision: observation.revision, verificationSimilarity: r, needsListening: true, groupSupported: true)
            }
        }
        return result
    }
}

extension VoiceObservation {
    // Conflict is review evidence only, never a prediction or a vote.
    var reviewAlternatives: [UUID] {
        guard direct == nil else { return [] }
        let strong = scores.filter { ($0.secondary ?? -1) >= 0.55 }.sorted { $0.id.uuidString < $1.id.uuidString }
        guard strong.count == 2, let a = strong[0].secondary, let b = strong[1].secondary,
              abs(a-b) < 0.10, max(strong[0].primary,strong[1].primary) >= 0.38 else { return [] }
        return strong.map(\.id)
    }
}
