import Foundation

/// Relate the separated, independently verified spans to a meeting roster.
/// All decisions are temporary. Never transfer a name through a chain of IDs.
enum ContinuousVoiceDecision {
    typealias Span = ContinuousVoiceScan.Sample
    private struct Vote {
        let span: Span
        let owner: VoiceEvidenceScore?
        let direct: UUID?
        let competing: Bool

        init(_ span: Span, profiles: [LocalVoiceprintProfile], id: UUID, revision: UUID) throws {
            self.span = span
            let scores = try profiles.map {
                try VoiceEvidenceScore(profile:$0,primary:span.primary,verification:span.secondary)
            }
            direct = LocalVoiceprintLibrary.directMatch(candidates:profiles,scores:scores,token:revision)?.profileID
            let winner = scores.first { s in
                guard let v = s.secondary, s.primary >= 0.30, v >= 0.51 else { return false }
                return scores.allSatisfy { other in
                    guard other.id != s.id else { return true }
                    guard let r = other.secondary else { return s.primary - other.primary >= 0.10 }
                    return s.primary > other.primary && v - r >= 0.05
                }
            }
            owner = winner?.id == id ? winner : nil
            competing = (direct != nil && direct != id) || (winner != nil && winner?.id != id)
        }
    }

    /// Recheck the primary and verification vectors of the very same
    /// historical sample. Two independent sources are needed for promotion.
    static func independentReferences(_ profile: LocalVoiceprintProfile, excluding key: String) -> Bool {
        let records = (profile.records ?? []).compactMap { record -> VoiceSampleSource? in
            guard record.verifierID == VoiceprintEmbedding.verifierID, record.verification?.count == 192,
                  let source = record.source, !source.meetingKey.isEmpty, source.meetingKey != key,
                  source.startMS >= 0, source.endMS > source.startMS else { return nil }
            return source
        }
        return records.contains { a in records.contains { b in
            a.meetingKey != b.meetingKey || a.endMS <= b.startMS || b.endMS <= a.startMS
        }}
    }

    private static func similar(_ a: Span, _ b: Span) -> Bool {
        a.source == b.source && !a.frames.overlaps(b.frames) &&
            VoiceprintQuality.similarity(a.primary,b.primary) >= 0.30 &&
            VoiceprintQuality.similarity(a.secondary,b.secondary) >= 0.53
    }

    /// Require two independent reciprocal supports. A common nearest name
    /// alone is not evidence that two original numbers describe one person.
    static func linked(_ left: [Span], _ right: [Span]) -> Bool {
        for (i,a) in left.enumerated() {
            for (j,b) in right.enumerated() where similar(a,b) {
                for other in left.dropFirst(i+1) where !a.frames.overlaps(other.frames) {
                    if right.indices.contains(where: {
                        $0 != j && !b.frames.overlaps(right[$0].frames) && similar(other,right[$0])
                    }) { return true }
                }
            }
        }
        return false
    }

    static func resolve(_ previous: [String:PreparedVoice], scans: [ContinuousVoiceScan], groups: [VoiceGroup],
                        trials: [VoiceTrial], profiles: [LocalVoiceprintProfile]) -> [String:PreparedVoice] {
        guard let first = scans.first, !first.key.isEmpty, !profiles.isEmpty, !previous.isEmpty,
              scans.allSatisfy({ $0.key == first.key && $0.revision == first.revision }),
              Set(scans.map(\.track)).count == scans.count,
              trials.allSatisfy({ $0.source.meetingKey == first.key && $0.observation.revision == first.revision }),
              profiles.allSatisfy({ p in
                  guard let records = p.records, records.count == p.vectors.count else { return false }
                  return records.allSatisfy { record in
                      guard let source = record.source else { return false }
                      return !source.meetingKey.isEmpty && source.meetingKey != first.key
                  }
              }) else { return previous }
        var result = previous
        let trialMap = Dictionary(grouping:trials,by:\.group)
        var clean = [String:[Span]]()
        var channels = [String:AudioTrack]()
        var promotable = Set<String>()
        for scan in scans {
            let batches = Dictionary(grouping:scan.samples,by:\.group)
            for group in groups where group.priorLabel == nil {
                if Task.isCancelled { return [:] }
                let k = group.id
                guard let prior = previous[k], prior.suggestion.revision == scan.revision,
                      let old = trialMap[k], !old.isEmpty, old.allSatisfy({ $0.source.track == scan.track }),
                      let samples = batches[k], (2...20).contains(samples.count),
                      samples.allSatisfy({ $0.source == group.source && $0.frames.lowerBound >= 0 &&
                          $0.frames.count >= 5 * ContinuousVoiceScan.rate &&
                          $0.primary.count == 256 && $0.secondary.count == 192 }),
                      zip(samples,samples.dropFirst()).allSatisfy({ $0.frames.upperBound <= $1.frames.lowerBound })
                else { continue }
                let person = prior.suggestion.profileID
                guard let profile = profiles.first(where: { $0.id == person }),
                      profile.name == prior.suggestion.name,
                      let votes = try? samples.map({ try Vote($0,profiles:profiles,id:person,revision:scan.revision) })
                else { continue }
                let candidates = votes.filter { $0.owner != nil }
                let core = candidates.filter { a in
                    candidates.contains { b in similar(a.span,b.span) && (a.direct == person || b.direct == person) }
                }
                guard core.count >= 2 else { continue }
                channels[k] = scan.track
                clean[k] = core.map(\.span)
                let distinct = independentReferences(profile,excluding:scan.key)
                // Localized evidence may highlight complete utterances within
                // an existing listening-only cluster. Never fill its textbox.
                if prior.groupOnly, !prior.automatic, !prior.linkedSamples.isEmpty,
                   prior.reviewCluster != nil, distinct {
                    let solid = core.filter { $0.direct == person }
                    for item in solid {
                        result[k]?.replay.merge(item.span.replay) { first, _ in first }
                    }
                }
                guard !prior.automatic, distinct, samples.count >= 3, core.count >= 3,
                      core.count * 2 > samples.count, !votes.contains(where:\.competing),
                      !old.contains(where:{ t in
                          guard let other = t.observation.direct else { return false }
                          return other.profileID != person
                      }),
                      core.filter({ $0.direct == person }).count >= 2,
                      core.contains(where: { ($0.owner?.primary ?? 0) >= 0.41 &&
                          ($0.owner?.secondary ?? 0) >= 0.62 && $0.direct == person })
                else { continue }
                promotable.insert(k)
            }
        }
        // Whole review rows advance together. Keep every ID pending if one
        // member disagrees, or if two automatic rows would collide by name.
        let byName = Dictionary(grouping:previous.keys) { previous[$0]?.suggestion.name ?? "" }
        for (name,keys) in byName where !name.isEmpty {
            let changing = keys.filter { promotable.contains($0) }
            guard !changing.isEmpty, let id = previous[changing[0]]?.suggestion.profileID,
                  keys.allSatisfy({ previous[$0]?.suggestion.profileID == id &&
                      (previous[$0]?.automatic == true || promotable.contains($0)) }),
                  changing.allSatisfy({ k in
                      guard let cluster = previous[k]?.reviewCluster else { return previous[k]?.groupOnly == false }
                      return previous.allSatisfy { key, value in value.reviewCluster != cluster || keys.contains(key) }
                  }) else { continue }
            let pairsOK = keys.indices.allSatisfy { i in
                keys.prefix(i).allSatisfy { other in
                    let k = keys[i]
                    guard channels[k] == channels[other], let a = clean[k], let b = clean[other] else { return false }
                    return linked(a,b)
                }
            }
            guard pairsOK else { continue }
            for k in changing {
                guard let prior = previous[k] else { continue }
                var suggestion = prior.suggestion
                suggestion.needsListening = false
                suggestion.groupSupported = true
                result[k] = PreparedVoice(suggestion:suggestion, automatic:true,clip:prior.clip,
                                          comparisons:prior.comparisons)
            }
        }
        for scan in scans where !scan.phrases.isEmpty {
            result = associateShorts(result,scan:scan,groups:groups,trials:trials,profiles:profiles)
        }
        return result
    }
    /// Short-only speakers are never assigned an automatic name. A link to
    /// a review row must be supported by both models, the external library,
    /// and a direct, independent long turn from every member of that row.
    static func associateShorts(_ previous: [String:PreparedVoice], scan: ContinuousVoiceScan,
                                groups:[VoiceGroup], trials:[VoiceTrial],
                                profiles:[LocalVoiceprintProfile]) -> [String:PreparedVoice] {
        var result = previous
        let sources = Dictionary(grouping:trials.filter { $0.source.track == scan.track },by:\.group)
        let byID = Dictionary(grouping:scan.phrases,by:\.group)
        let long = Set(scan.samples.map(\.group))
        var anchors = [String:[Span]]()
        for item in scan.samples {
            guard let prior = previous[item.group],
                  let vote = try? Vote(item,profiles:profiles,id:prior.suggestion.profileID,revision:scan.revision),
                  vote.direct == prior.suggestion.profileID, !vote.competing else { continue }
            anchors[item.group,default:[]].append(item)
        }
        for group in groups {
            guard let prior = previous[group.id] else { continue }
            for t in sources[group.id] ?? [] {
                guard t.observation.direct?.profileID == prior.suggestion.profileID,
                      t.source.endMS - t.source.startMS >= 5000, t.observation.speechSeconds >= 4,
                      let v = t.observation.secondary else { continue }
                let span = Span(group:group.id,source:group.source,
                                frames:(t.source.startMS*16)..<(t.source.endMS*16),
                                primary:t.observation.primary,secondary:v)
                anchors[group.id,default:[]].append(span)
            }
        }

        for group in groups where group.priorLabel == nil && group.windows.isEmpty {
            if Task.isCancelled { return [:] }
            let k = group.id
            guard result[k] == nil, !long.contains(k), let batch = byID[k], batch.count >= 2,
                  batch.allSatisfy({ $0.source == group.source && (24000..<80000).contains($0.frames.count) }),
                  zip(batch,batch.dropFirst()).allSatisfy({ $0.frames.upperBound <= $1.frames.lowerBound }),
                  let old = sources[k], !old.isEmpty, old.allSatisfy({ $0.observation.direct == nil }) else { continue }
            var votes = [(Span,VoiceEvidenceScore)]()
            var conflicts = Set<UUID>()
            for item in batch {
                guard let scores = try? profiles.map({
                    try VoiceEvidenceScore(profile:$0,primary:item.primary,verification:item.secondary)
                }) else { continue }
                for s in scores {
                    guard let v = s.secondary, s.primary >= 0.28, v >= 0.48,
                          scores.allSatisfy({ o in o.id == s.id ||
                              (s.primary > o.primary && v > (o.secondary ?? -1)) }) else { continue }
                    conflicts.insert(s.id)
                    if scores.allSatisfy({ o in o.id == s.id || (s.primary-o.primary >= 0.025 &&
                        v-(o.secondary ?? -1) >= 0.065 && (o.secondary != nil || s.primary-o.primary >= 0.10)) }) {
                        votes.append((item,s))
                    }
                }
            }
            guard votes.count >= 2, votes.count * 2 > batch.count, conflicts.count == 1,
                  let winner = votes.max(by: { ($0.1.secondary ?? 0) < ($1.1.secondary ?? 0) }),
                  let person = profiles.first(where: { $0.id == winner.1.id }),
                  independentReferences(person,excluding:scan.key),
                  votes.allSatisfy({ x in votes.allSatisfy { y in
                      x.0.frames == y.0.frames || similar(x.0,y.0)
                  } }),
                  let clip = group.shortWindows.first(where: { c in
                      c.source == group.source && c.attributionStatus == .attributed &&
                      c.startTime*16000 <= Double(winner.0.frames.lowerBound)+1 &&
                      c.endTime*16000 >= Double(winner.0.frames.upperBound)-1
                  }) else { continue }
            let hint = VoiceprintSuggestion(profileID:person.id,name:person.name,similarity:winner.1.primary,
                revision:scan.revision,verificationSimilarity:winner.1.secondary,needsListening:true,groupSupported:true)
            let rows = previous.filter { $0.value.suggestion.profileID == person.id && $0.value.suggestion.revision == scan.revision }
            let confirmed = rows.filter { $0.value.automatic }
            let pending = rows.filter { $0.value.groupOnly && !$0.value.linkedSamples.isEmpty }
            let peers = votes.map(\.0)
            // No transitive membership through a previously added short ID.
            // Preserve the user's ability to split a pending row at any time.
            if let cluster = pending.values.first?.reviewCluster, pending.count >= 2, !confirmed.isEmpty,
               pending.allSatisfy({ $0.value.reviewCluster == cluster }),
               result.filter({ $0.value.reviewCluster == cluster }).count == pending.count,
               rows.allSatisfy({ id,_ in
                   guard let bank = anchors[id] else { return false }
                   return peers.filter { x in bank.contains { similar(x,$0) } }.count >= 2
               }) {
                var match = PreparedVoice(suggestion:hint,automatic:false,clip:clip,reviewCluster:cluster,groupOnly:true)
                let members = groups.compactMap { pending[$0.id] }
                match.comparisons = members.map(\.clip) + (members.first?.comparisons ?? [])
                match.linkedSamples = Set(members.map { $0.clip.id }).union([clip.id])
                match.conflictingSamples = Set(members.flatMap(\.conflictingSamples))
                for id in pending.keys {
                    result[id]?.comparisons.insert(clip,at:0)
                    result[id]?.linkedSamples.insert(clip.id)
                }
                result[k] = match
            } else if votes.count == batch.count,
                      votes.allSatisfy({ $0.1.primary >= 0.38 && ($0.1.secondary ?? 0) >= 0.60 }),
                      votes.reduce(0,{ $0+$1.0.frames.count }) >= 80_000,
                      rows.isEmpty || confirmed.contains(where: { id,_ in linked(peers,anchors[id] ?? []) }) {
                result[k] = PreparedVoice(suggestion:hint,automatic:false,clip:clip)
            }
        }
        return result
    }
}
