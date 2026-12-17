import Foundation

/// A temporary, open-set decision for a meeting roster. It has no write path
/// to the transcript or voice bank. Historical profiles have already been
/// restricted to independently sourced recordings outside the meeting.
enum MeetingVoicePolicy {
    private struct Pair {
        let first: [Float]
        let second: [Float]

        func comparison(_ other: Self) -> (p: Float, v: Float) {
            (VoiceprintQuality.similarity(first, other.first),
             VoiceprintQuality.similarity(second, other.second))
        }

        static func center(_ items: [Pair]) -> Pair? {
            guard !items.isEmpty else { return nil }
            var p = [Float](repeating: 0, count: 256)
            var v = [Float](repeating: 0, count: 192)
            for x in items {
                for i in p.indices { p[i] += x.first[i] }
                for i in v.indices { v[i] += x.second[i] }
            }
            guard let a = try? VoiceprintQuality.normalized(p),
                  let b = try? VoiceprintQuality.normalized(v, dimensions: 192) else { return nil }
            return Pair(first: a, second: b)
        }
    }

    /// Score a person's historical consistency separately from the nearest
    /// other person. Only genuine pairs of features are calibration samples.
    private struct Reference {
        let profile: LocalVoiceprintProfile
        let pairs: [Pair]
        let center: Pair?
        let typical: Float
        var rival: Float = -1

        init(_ profile: LocalVoiceprintProfile, excluding key: String) {
            self.profile = profile
            var vectors = [Pair]()
            var sources = [VoiceSampleSource]()
            for (record, primary) in zip(profile.records ?? [], profile.vectors) {
                guard let s = record.source, s.meetingKey != key, !s.meetingKey.isEmpty,
                      s.startMS >= 0, s.endMS > s.startMS,
                      record.verifierID == VoiceprintEmbedding.verifierID,
                      let v = record.verification, let a = try? VoiceprintQuality.normalized(primary),
                      let b = try? VoiceprintQuality.normalized(v, dimensions: 192),
                      !sources.contains(where: {
                          $0.meetingKey == s.meetingKey && min($0.endMS, s.endMS) > max($0.startMS, s.startMS)
                      }) else { continue }
                sources.append(s)
                vectors.append(.init(first: a, second: b))
            }
            pairs = vectors
            center = Pair.center(vectors)
            // Bound calibration cost on large archives. The score itself uses
            // the entire matching set, including all recording environments.
            let sample = Array(vectors.prefix(10))
            var similarities = [Float]()
            for i in sample.indices {
                for j in 0..<i { similarities.append(sample[i].comparison(sample[j]).v) }
            }
            similarities.sort()
            typical = similarities.isEmpty ? 0.75 : similarities[similarities.count / 2]
        }

        var threshold: Float {
            let within = min(0.68, max(0.60, 0.61 + (typical - 0.70) * 0.24))
            return max(within, min(0.78, rival + 0.065))
        }

        func paired(_ x: Pair) -> Bool {
            pairs.contains {
                let s = x.comparison($0)
                return s.p >= 0.30 && s.v >= 0.52
            }
        }
    }

    private struct Clip {
        let trial: VoiceTrial
        let turn: TranscriptDisplayTurn
        let voice: Pair
    }
    private struct Group {
        let id: String
        let all: [Clip]
        let core: [Clip]
        let voice: Pair
        let best: VoiceEvidenceScore
        let votes: Int
        let distinct: Bool
        let independent: Bool
        let anchor: Clip
        var score: Float { best.secondary ?? -1 }
        var token: UUID { anchor.trial.observation.revision }

        func result(automatic: Bool = false, hidden: Bool = false) -> PreparedVoice {
            let hint = VoiceprintSuggestion(profileID: best.id, name: best.name ?? "",
                similarity: best.primary, revision: token, verificationSimilarity: best.secondary,
                needsListening: !automatic, groupSupported: true)
            return PreparedVoice(suggestion: hint, automatic: automatic, clip: anchor.turn, groupOnly: hidden)
        }
    }

    private static func joint(_ s: VoiceEvidenceScore) -> Float {
        0.35 * s.primary + 0.65 * (s.secondary ?? -1)
    }

    private static func leads(_ s: VoiceEvidenceScore, in scores: [VoiceEvidenceScore],
                              margin: Float, primarySlack: Float) -> Bool {
        guard let v = s.secondary else { return false }
        return scores.allSatisfy { r in
            if r.id == s.id { return true }
            guard let other = r.secondary else { return s.primary - r.primary >= max(0.08, margin) }
            return s.primary >= r.primary - primarySlack && v - other >= margin &&
                joint(s) - joint(r) >= margin * 0.85
        }
    }

    private static func group(_ source: VoiceGroup, _ trials: [VoiceTrial], _ refs: [Reference]) -> Group? {
        let turns = source.reviewWindows
        var clips = [Clip]()
        var end = -1
        for t in trials.sorted(by: { $0.source.startMS < $1.source.startMS }) {
            guard let clip = turns.first(where: { $0.id == t.id && $0.speakerID == source.id }),
                  clip.attributionStatus == .attributed, clip.sourceEvidence != .possibleEcho,
                  clip.endTime - clip.startTime >= 5, t.group == source.id,
                  t.observation.speechSeconds >= 4, t.source.startMS >= end,
                  t.source.endMS - t.source.startMS >= 5000,
                  t.observation.primary.count == 256, let v = t.observation.secondary, v.count == 192
            else { continue }
            end = t.source.endMS
            clips.append(Clip(trial: t, turn: clip, voice: .init(first: t.observation.primary, second: v)))
        }
        guard let first = clips.first, clips.count <= 13,
              Set(clips.map(\.trial.id)).count == clips.count,
              source.groupingWindows.allSatisfy({ $0.source == first.turn.source }) else { return nil }
        // A hub with a clear majority must exist. Outliers still count in the
        // denominator and contradictory direct votes are considered below.
        let core = clips.map { a in
            clips.filter {
                let s = a.voice.comparison($0.voice)
                return s.p >= 0.27 && s.v >= 0.50
            }
        }.max { $0.count < $1.count } ?? []
        guard core.count * 2 > clips.count, let center = Pair.center(core.map(\.voice)),
              let scores = try? refs.map({
                  try VoiceEvidenceScore(profile: $0.profile, primary: center.first, verification: center.second)
              }), let best = scores.filter({ $0.secondary != nil }).max(by: { joint($0) < joint($1) }),
              let ref = refs.first(where: { $0.profile.id == best.id }), !ref.pairs.isEmpty,
              let anchor = core.max(by: { center.comparison($0.voice).v < center.comparison($1.voice).v })
        else { return nil }
        let votes = core.filter { item in
            let all = item.trial.observation.scores
            guard let s = all.first(where: { $0.id == best.id }),
                  s.primary >= 0.26, (s.secondary ?? -1) >= 0.47,
                  ref.paired(item.voice) else { return false }
            return leads(s, in: all, margin: 0.045, primarySlack: 0.07)
        }.count
        let distinct = leads(best, in: scores, margin: 0.095, primarySlack: 0.05)
        let paired = ref.paired(center)
        let strong = paired && best.primary >= 0.38 && (best.secondary ?? -1) >= ref.threshold &&
            leads(best, in: scores, margin: 0.115, primarySlack: 0.035)
        return Group(id: source.id, all: clips, core: core, voice: center, best: best,
                     votes: votes, distinct: distinct && paired, independent: strong, anchor: anchor)
    }

    /// Independent agreement across the entire ID can corroborate a visible
    /// suggestion. A centroid alone cannot pass this check. Even an outlier
    /// with both models favoring someone else vetoes the promotion.
    private static func repeatable(_ g: Group, prior: PreparedVoice) -> Bool {
        let n = g.all.count
        let id = g.best.id
        guard prior.visibleName != nil, prior.suggestion.profileID == id, g.distinct,
              g.core.count >= 2, g.core.count * 3 >= n * 2, g.votes > n / 2,
              g.best.primary >= 0.34, g.score >= 0.56,
              g.anchor.trial.observation.repeated.contains(id) || n >= 3 else { return false }

        var jointWins = 0, direct = 0, seconds = 0.0
        let members = Set(g.core.map(\.trial.id))
        for item in g.all {
            let obs = item.trial.observation
            let paired = obs.scores.filter { $0.secondary != nil }
            guard let p = obs.scores.max(by: { $0.primary < $1.primary }),
                  let v = paired.max(by: { ($0.secondary ?? -1) < ($1.secondary ?? -1) }),
                  p.id == v.id else { continue }
            guard p.id == id else { return false }
            guard members.contains(item.trial.id), p.primary >= 0.26, (v.secondary ?? -1) >= 0.47,
                  obs.scores.allSatisfy({ $0.id == id || (p.primary > $0.primary &&
                      (v.secondary ?? -1) - ($0.secondary ?? -1) >= 0.045) }) else { continue }
            jointWins += 1
            seconds += obs.speechSeconds
            if obs.direct?.profileID == id { direct += 1 }
        }
        return jointWins >= 2 && jointWins * 2 >= n && seconds >= 10 &&
            (direct >= 2 || (direct == 1 && g.anchor.trial.observation.repeated.contains(id)))
    }

    static func resolve(groups: [VoiceGroup], batches: [String:[VoiceTrial]],
                        initial: [String:PreparedVoice], profiles: [LocalVoiceprintProfile],
                        observed: [String:Set<UUID>]) -> [String:PreparedVoice] {
        let all = batches.values.flatMap { $0 }
        guard let first = all.first else { return initial }
        let key = first.source.meetingKey
        guard !key.isEmpty, all.allSatisfy({ $0.source.meetingKey == key &&
            $0.observation.revision == first.observation.revision }) else { return [:] }
        var refs = profiles.map { Reference($0, excluding: key) }
        guard refs.contains(where: { !$0.pairs.isEmpty }) else { return initial }
        for i in refs.indices {
            guard let x = refs[i].center else { continue }
            var nearest: Float = -1
            for j in refs.indices where j != i {
                if let y = refs[j].center { nearest = max(nearest, x.comparison(y).v) }
            }
            refs[i].rival = nearest
        }

        var result = initial
        var eligible = [Group]()
        var trusted = [String:Group]()
        var anonymous = [Group]()
        for source in groups where source.priorLabel == nil {
            guard !Task.isCancelled else { return [:] }
            let id = source.id, batch = batches[id] ?? []
            let long = source.reviewWindows
            // Keep short-only decisions and legacy primary-only recognition
            // isolated. Neither can generate a new automatic name here.
            guard !long.isEmpty, var winners = observed[id], winners.count <= 1 else { continue }
            guard let g = group(source, batch, refs) else {
                // Conflicting long clips must not be rescued by an isolated
                // weak peak when a majority cannot be established.
                let dual = batch.filter { $0.observation.secondary != nil && $0.observation.speechSeconds >= 4 }
                if dual.count >= 2, let prior = initial[id], !prior.automatic,
                   prior.suggestion.verificationSimilarity != nil && !prior.groupOnly {
                    result[id] = nil
                }
                continue
            }
            winners.formUnion(batch.compactMap { $0.observation.direct?.profileID })
            for trial in batch {
                for s in trial.observation.scores where s.primary >= 0.36 && (s.secondary ?? -1) >= 0.55 {
                    if leads(s, in: trial.observation.scores, margin: 0.085, primarySlack: 0.04) {
                        winners.insert(s.id)
                    }
                }
            }
            if let prior = initial[id], !prior.groupOnly { winners.insert(prior.suggestion.profileID) }
            guard winners.isEmpty || (winners.count == 1 && winners.contains(g.best.id)) else {
                result[id] = nil
                continue
            }
            let n = g.all.count
            let sustained = g.votes >= 2 && g.votes * 2 > n
            let reliable = g.independent && g.core.count * 5 >= n * 4 &&
                g.votes * 3 >= n * 2 && (n >= 3 || (n == 2 && g.score >= 0.72 &&
                g.best.primary >= 0.48 && g.anchor.trial.observation.repeated.contains(g.best.id))) &&
                g.core.reduce(0.0, { $0 + $1.trial.observation.speechSeconds }) >= 10
            if reliable {
                result[id] = g.result(automatic: true)
            } else if let prior = initial[id], !prior.groupOnly {
                // A high relative rank is insufficient if the owner might be
                // absent. Check absolute scores and evidence across this ID.
                let peak = prior.suggestion
                let clearSingle = peak.similarity >= 0.53 && (peak.verificationSimilarity ?? -1) >= 0.70
                let supported = g.distinct && sustained && g.best.primary >= 0.34 && g.score >= 0.56
                if !prior.automatic && !supported && !(clearSingle && (n <= 2 || g.votes * 2 >= n)) {
                    result[id] = nil
                }
            } else if g.independent && sustained && n >= 3 {
                result[id] = g.result()
            }
            if g.core.count * 5 >= n * 4 { eligible.append(g) }
            if let prior = result[id], !prior.automatic && repeatable(g, prior: prior) {
                trusted[id] = g
            }
            if g.core.count >= 3 && g.core.count * 3 >= n * 2 { anonymous.append(g) }
        }
        link(eligible, results: &result)
        linkNeighbors(anonymous, results: &result)
        // A new automatic name must not split a pre-existing review row,
        // nor cause unrelated automatic names to collapse into one row.
        let byPerson = Dictionary(grouping: trusted.values, by: { $0.best.id })
        for (person, candidates) in byPerson where candidates.count == 1 {
            guard let g = candidates.first, result[g.id]?.reviewCluster == nil,
                  result[g.id]?.automatic == false,
                  !result.values.contains(where: { $0.automatic && $0.suggestion.profileID == person })
            else { continue }
            result[g.id] = g.result(automatic: true)
        }
        // The form groups automatic names. A second new prediction for the
        // same person must also pass the cross-ID comparison before it can
        // be prefilled. Keep incompatible groups available for review.
        let automatic = Dictionary(grouping: result.keys.filter { result[$0]?.automatic == true }) {
            result[$0]?.suggestion.profileID
        }
        for ids in automatic.values where ids.count > 1 {
            guard let first = ids.first, let cluster = result[first]?.reviewCluster,
                  ids.allSatisfy({ result[$0]?.reviewCluster == cluster }) else {
                for id in ids where initial[id]?.automatic != true {
                    if let g = eligible.first(where: { $0.id == id }) {
                        var review = g.result()
                        review.reviewCluster = result[id]?.reviewCluster
                        result[id] = review
                    }
                }
                continue
            }
        }
        return result.filter { !$0.value.groupOnly || $0.value.reviewCluster != nil }
    }

    private static func link(_ groups: [Group], results: inout [String:PreparedVoice]) {
        // Match disjoint pairs. A single clean word cannot vouch for an
        // entire group, even if it resembles every utterance in that group.
        var sets = [[Group]]()
        for g in groups.sorted(by: { $0.id < $1.id }) {
            guard g.core.count >= 2 else { continue }
            var eligible = [(Int,Float)]()
            for (i, cluster) in sets.enumerated() {
                var floor: Float = 1
                for peer in cluster {
                    guard let value = linkScore(g, peer, results) else { floor = -1; break }
                    floor = min(floor, value)
                }
                if floor > 0 { eligible.append((i,floor)) }
            }
            eligible.sort { $0.1 > $1.1 }
            if let top = eligible.first {
                if eligible.count == 1 || top.1 - eligible[1].1 >= 0.08 { sets[top.0].append(g) }
            } else { sets.append([g]) }
        }
        for cluster in sets where cluster.count > 1 {
            // Never reuse an older review bucket. An old member may have
            // failed this stricter comparison or have only a short clip.
            let anchor = UUID()
            let known = cluster.contains { results[$0.id]?.visibleName != nil }
            let agreed = cluster.allSatisfy { $0.best.id == cluster[0].best.id }
            let promote = agreed && known && cluster.allSatisfy {
                $0.independent && $0.votes >= 2 && $0.votes * 3 >= $0.all.count * 2
            } && cluster.reduce(0, { $0 + $1.votes }) >= 4
            for item in cluster {
                let id = item.id
                if promote {
                    var voice = item.result(automatic: true)
                    voice.reviewCluster = anchor
                    results[id] = voice
                } else if results[id]?.automatic != true {
                    var voice = item.result(hidden: !known)
                    voice.reviewCluster = anchor
                    results[id] = voice
                }
            }
        }
    }

    /// A separate, review-only path for nearby, still anonymous groups.
    /// Each must be the other's unique closest neighbor, including already
    /// named competitors. Require three disjoint matches in the same half
    /// hour, and never use this association to infer a person's name.
    private static func linkNeighbors(_ groups: [Group], results: inout [String:PreparedVoice]) {
        guard groups.count >= 2 else { return }
        var nearest = [String:String]()
        for g in groups where results[g.id] == nil {
            guard !Task.isCancelled else { return }
            var ranked = [(String,Float)]()
            for peer in groups where peer.id != g.id {
                let s = g.voice.comparison(peer.voice)
                ranked.append((peer.id, 0.35 * s.p + 0.65 * s.v))
            }
            ranked.sort { $0.1 > $1.1 }
            if let best = ranked.first, ranked.count == 1 || best.1 - ranked[1].1 >= 0.08 {
                nearest[g.id] = best.0
            }
        }
        for g in groups {
            guard let id = nearest[g.id], g.id < id, nearest[id] == g.id,
                  let peer = groups.first(where: { $0.id == id }),
                  linkScore(g, peer, results, nearby: true) != nil else { continue }
            let bucket = UUID()
            for item in [g, peer] {
                var match = item.result(hidden: true)
                match.reviewCluster = bucket
                results[item.id] = match
            }
        }
    }

    private static func linkScore(_ a: Group, _ b: Group, _ current: [String:PreparedVoice],
                                  nearby: Bool = false) -> Float? {
        let x = a.anchor.trial.source, y = b.anchor.trial.source
        guard x.meetingKey == y.meetingKey, x.track == y.track, a.anchor.turn.source == b.anchor.turn.source,
              a.token == b.token, a.id != b.id else { return nil }
        let named = current[a.id]?.visibleName != nil || current[b.id]?.visibleName != nil
        let auto = current[a.id]?.automatic == true || current[b.id]?.automatic == true
        if named {
            guard a.best.id == b.best.id, a.distinct, b.distinct,
                  a.votes >= 2, b.votes >= 2, a.votes * 2 > a.all.count, b.votes * 2 > b.all.count,
                  a.score >= 0.55, b.score >= 0.55 else { return nil }
            if auto && !(a.independent && b.independent && a.votes * 3 >= a.all.count * 2 &&
                         b.votes * 3 >= b.all.count * 2) { return nil }
        } else {
            // Weak identities stay anonymous. Do not turn a tie between
            // plausible known speakers into an anonymous merge.
            if a.score >= 0.55 || b.score >= 0.55 {
                guard a.best.id == b.best.id, a.distinct, b.distinct else { return nil }
            }
        }
        let center = a.voice.comparison(b.voice)
        let minPrimary: Float = nearby ? 0.40 : (named ? 0.39 : 0.47)
        let minVerifier: Float = nearby ? 0.61 : (named ? 0.62 : 0.68)
        guard center.p >= minPrimary, center.v >= minVerifier else { return nil }
        var edges = [(UUID,UUID,Float)]()
        for left in a.core {
            for right in b.core {
                let l = left.trial, r = right.trial
                guard l.id != r.id, min(l.source.endMS,r.source.endMS) <= max(l.source.startMS,r.source.startMS)
                else { return nil }
                if nearby && abs(l.source.startMS - r.source.startMS) > 1_800_000 { continue }
                let s = left.voice.comparison(right.voice)
                if s.p >= 0.32 && s.v >= (named || nearby ? 0.55 : 0.60) {
                    edges.append((l.id,r.id,0.35 * s.p + 0.65 * s.v))
                }
            }
        }
        var used = Set<UUID>()
        for edge in edges.sorted(by: { $0.2 > $1.2 }) where !used.contains(edge.0) && !used.contains(edge.1) {
            used.insert(edge.0)
            used.insert(edge.1)
        }
        guard used.count >= (nearby ? 6 : 4), used.count >= min(a.core.count, b.core.count) else { return nil }
        return 0.35 * center.p + 0.65 * center.v
    }
}
