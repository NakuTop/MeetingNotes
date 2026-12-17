import Foundation

/// Use the meeting's offline clusters as anchors. Two different speakers in the
/// same request may not claim the same anchor. A number from another request
/// conveys no information, even if both requests contain only one speaker.
struct CloudSpeakerAlignment {
    private var assigned: [CloudSpeaker: String] = [:]
    private var ambiguous = Set<CloudSpeaker>()

    init(drafts: [TranscriptDraft], index: SpeakerEvidenceIndex) {
        var support: [CloudSpeaker: [String: Double]] = [:]
        for row in drafts {
            guard let token = row.cloudSpeaker else { continue }
            let evidence = index.evidence(start: row.startTime, end: row.endTime)
            guard evidence.status == .attributed, let speaker = evidence.rawSpeakerID else { continue }
            support[token, default: [:]][speaker, default: 0] += row.endTime - row.startTime
        }
        var byRequest: [UUID: [(CloudSpeaker, String, Double)]] = [:]
        for (token, votes) in support {
            guard let best = votes.max(by: { $0.value < $1.value }),
                  best.value >= 0.65 * votes.values.reduce(0, +) else {
                ambiguous.insert(token); continue
            }
            byRequest[token.request, default: []].append((token, best.key, best.value))
        }
        for group in byRequest.values {
            var claimed = Set<String>()
            for (token, id, _) in group.sorted(by: { $0.2 == $1.2 ? $0.0.number < $1.0.number : $0.2 > $1.2 }) {
                if claimed.insert(id).inserted { assigned[token] = id }
            }
        }
    }

    func resolve(_ token: CloudSpeaker, local: SpeakerEvidence) -> SpeakerEvidence {
        if local.status == .overlapping || ambiguous.contains(token) { return local }
        if let id = assigned[token] {
            if local.rawSpeakerID == id { return local }
            return .init(rawSpeakerID: id, status: .inferred, hint: .init(candidateSpeakerID: id,
                alternativeSpeakerID: local.rawSpeakerID ?? local.hint?.candidateSpeakerID, reason: .competingSpeakers))
        }
        // No independent anchor. Keep the speaker separate within the chunk,
        // and do not use these spans to enroll or train a familiar voice.
        let id = "cloud/\(token.request)/\(token.number)"
        return .init(rawSpeakerID: id, status: .inferred, hint: .init(candidateSpeakerID: id,
            alternativeSpeakerID: local.rawSpeakerID, reason: .insufficientCoverage))
    }
}
