import Foundation

/// Scores are cosines in separate feature spaces. They are not probabilities.
/// A strong secondary score cannot rescue a competing or missing primary voice.
struct VoiceEvidenceScore: Sendable {
    let id: UUID
    let name: String?
    let primary: Float
    let secondary: Float?

    init(id: UUID, primary: Float, secondary: Float?) {
        self.id = id
        name = nil
        self.primary = primary
        self.secondary = secondary
    }

    init(profile: LocalVoiceprintProfile, primary: [Float], verification: [Float]?) throws {
        id = profile.id
        name = profile.name
        let first = try profile.vectors.map {
            VoiceprintQuality.similarity(primary, try VoiceprintQuality.normalized($0))
        }
        self.primary = Self.support(first) ?? -1
        guard let verification else { secondary = nil; return }
        let second = try (profile.records ?? []).compactMap { record -> Float? in
            guard record.verifierID == VoiceprintEmbedding.verifierID, let v = record.verification else { return nil }
            return VoiceprintQuality.similarity(verification, try VoiceprintQuality.normalized(v, dimensions: 192))
        }
        secondary = Self.support(second)
    }

    private static func support(_ scores: [Float]) -> Float? {
        let ranked = scores.sorted(by: >)
        guard let best = ranked.first else { return nil }
        return ranked.count == 1 ? best : 0.6 * best + 0.4 * ranked[1]
    }

    private var joint: Float? { secondary.map { 0.35 * primary + 0.65 * $0 } }

    func strong(against others: [Self]) -> Bool {
        guard primary >= 0.80, primary - (others.map(\.primary).max() ?? -1) >= 0.08 else { return false }
        let runner = others.compactMap(\.secondary).max() ?? -1
        guard let secondary else { return runner < 0.70 }
        return secondary >= 0.70 && secondary - runner >= 0.09
    }

    enum Purpose { case candidate, confirmedSample }

    // Additional evidence is only used to propose a name or to validate a
    // clip explicitly confirmed by the user. Never assign or train on a guess.
    func supports(_ purpose: Purpose, against others: [Self]) -> Bool {
        let candidate = purpose == .candidate
        guard let secondary, let joint, primary >= 0.38,
              secondary >= (candidate ? 0.58 : 0.55) else { return false }
        for other in others {
            // Never give a legacy identity an artificial zero in the second model.
            guard let rival = other.secondary, let jointRival = other.joint else {
                if primary - other.primary < 0.08 { return false }
                continue
            }
            if primary < other.primary - 0.06 || secondary - rival < 0.10 ||
                joint - jointRival < (candidate ? 0.105 : 0.10) { return false }
        }
        return true
    }
}
