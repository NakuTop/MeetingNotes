import Foundation

/// Manual links from a split group are display hints only. They must never
/// supply a transcript label, a voiceprint or a vote for a different segment.
enum VoiceEnvironment {
    @MainActor static func partialNames(_ meeting: MeetingRecord) -> [String: String] {
        let names = meeting.speakerDisplayNames
        guard !names.isEmpty else { return [:] }
        let people = MeetingSpeakerIdentities(meeting: meeting)
        var links = [String: Set<String>]()
        for row in meeting.transcripts where row.isFinal && row.attributionStatus == .manuallyAssigned {
            guard let from = row.automaticSpeakerID, let to = row.speakerID, from != to,
                  names[from] == nil, row.automaticSpeakerStatusRawValue != SpeakerAttributionStatus.overlapping.rawValue
            else { continue }
            links[from, default: []].insert(people.representative(to))
        }
        return links.compactMapValues { ids in
            guard ids.count == 1, let id = ids.first else { return nil }
            return names[id]
        }
    }

    /// Never use a same-meeting recording for the independent comparison.
    static func references(for person: VoiceprintProfileSummary, excluding meeting: UUID,
                           available: Set<String>, track: AudioTrack) -> [VoiceSampleInfo] {
        person.references(excluding: meeting)
            .filter { $0.enhanced && available.contains($0.source?.meetingKey ?? "") }
            .sorted { a, b in
                let differentA = a.source?.track != track
                let differentB = b.source?.track != track
                if differentA != differentB { return differentA }
                return (a.quality ?? 0.7) > (b.quality ?? 0.7)
            }
    }

    static func independent(_ observation: VoiceObservation, id: UUID,
                            profiles: [LocalVoiceprintProfile], excluding meeting: UUID) throws -> Bool {
        guard let verification = observation.secondary else { return false }
        let outside = profiles.compactMap { profile -> LocalVoiceprintProfile? in
            guard profile.modelID == VoiceprintEmbedding.currentModelID else { return nil }
            return profile.outside(meeting)?.matchingSet
        }
        guard let person = outside.first(where: { $0.id == id }),
              person.records?.contains(where: { $0.info.enhanced }) == true else { return false }
        let scores = try outside.map {
            try VoiceEvidenceScore(profile: $0, primary: observation.primary, verification: verification)
        }
        guard let own = scores.first(where: { $0.id == id }),
              let second = own.secondary, own.primary >= 0.65, second >= 0.58 else { return false }
        let others = scores.filter { $0.id != id }
        return own.supports(.confirmedSample, against: others) && others.allSatisfy {
            guard let other = $0.secondary else { return false }
            return own.primary - $0.primary >= 0.12 && second - other >= 0.12
        }
    }

    static func best(_ cards: [VoiceAnswerCard], limit: Int = 3) -> [VoiceAnswerCard] {
        var seen = Set<UUID>()
        var picked = [VoiceAnswerCard]()
        for card in cards.sorted(by: { $0.rank == $1.rank ? $0.question.key < $1.question.key : $0.rank > $1.rank }) {
            guard let person = card.verified?.observation.direct?.profileID,
                  !seen.contains(person), picked.count < limit else { continue }
            let s = card.question.source
            if picked.contains(where: {
                let old = $0.question.source
                return s.meetingKey == old.meetingKey && min(s.endMS, old.endMS) - max(s.startMS, old.startMS) > -1000
            }) { continue }
            seen.insert(person)
            picked.append(card)
        }
        return picked
    }
}
