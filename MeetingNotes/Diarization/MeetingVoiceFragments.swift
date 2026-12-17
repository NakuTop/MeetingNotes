import Foundation

/// A temporary partition of the clean, independent long turns. No transcript
/// IDs, embeddings, or labels are rewritten. At most 13 turns per source ID.
struct MeetingVoiceFragments {
    private struct Similarity {
        let p: Float
        let v: Float
        var joint: Float { 0.35 * p + 0.65 * v }
    }

    private struct Voice {
        let primary: [Float]
        let verifier: [Float]

        func compare(_ other: Self) -> Similarity {
            Similarity(p: VoiceprintQuality.similarity(primary, other.primary),
                       v: VoiceprintQuality.similarity(verifier, other.verifier))
        }

        static func mean(_ clips: [Clip]) -> Voice? {
            var p = [Float](repeating: 0, count: 256)
            var v = [Float](repeating: 0, count: 192)
            for item in clips {
                for i in p.indices { p[i] += item.voice.primary[i] }
                for i in v.indices { v[i] += item.voice.verifier[i] }
            }
            guard let first = try? VoiceprintQuality.normalized(p),
                  let second = try? VoiceprintQuality.normalized(v, dimensions: 192) else { return nil }
            return Voice(primary: first, verifier: second)
        }
    }

    private struct Clip {
        let trial: VoiceTrial
        let turn: TranscriptDisplayTurn
        let voice: Voice
        var direct: UUID? { trial.observation.direct?.profileID }
    }

    private struct Part {
        let id: String
        let all: [Clip]
        let members: [Clip]
        let center: Voice
        let anchor: Clip
        let alternative: Clip?
        var direct: Set<UUID> { Set(all.compactMap(\.direct)) }
        var covered: Bool { members.count * 3 >= all.count * 2 }
    }

    private var samples = [String:[Clip]]()
    private var parts = [Part]()
    private var mixed = Set<String>()

    init(groups: [VoiceGroup], batches: [String:[VoiceTrial]]) {
        for group in groups where group.priorLabel == nil {
            if Task.isCancelled { return }
            let windows = group.reviewWindows
            guard windows.count >= 2, let batch = batches[group.id], let first = batch.first,
                  batch.count <= 17, Set(batch.map(\.id)).count == batch.count,
                  batch.allSatisfy({ $0.source.track == first.source.track &&
                      $0.source.meetingKey == first.source.meetingKey &&
                      $0.observation.revision == first.observation.revision && $0.group == group.id }),
                  group.groupingWindows.allSatisfy({ $0.source == group.source }) else { continue }
            var clips = [Clip]()
            var transcripts = Set<UUID>()
            var end = 0
            for t in batch.sorted(by: { $0.source.startMS < $1.source.startMS }) {
                let source = t.source
                guard let turn = windows.first(where: { $0.id == t.id && $0.speakerID == group.id }),
                      turn.attributionStatus == .attributed, turn.sourceEvidence != .possibleEcho,
                      turn.startTime.isFinite, turn.endTime.isFinite, turn.startTime >= 0,
                      turn.endTime - turn.startTime >= 5, turn.endTime - turn.startTime <= 20.001,
                      abs(turn.startTime * 1000 - Double(source.startMS)) <= 1,
                      abs(turn.endTime * 1000 - Double(source.endMS)) <= 1,
                      source.startMS >= end, source.endMS - source.startMS >= 5000,
                      !turn.transcriptIDs.isEmpty, transcripts.isDisjoint(with: turn.transcriptIDs),
                      t.observation.speechSeconds >= 4, t.observation.speechSeconds <= 20.001,
                      let verification = t.observation.secondary,
                      let p = try? VoiceprintQuality.normalized(t.observation.primary),
                      let v = try? VoiceprintQuality.normalized(verification, dimensions: 192) else { continue }
                clips.append(Clip(trial:t, turn:turn, voice:Voice(primary:p, verifier:v)))
                end = source.endMS
                transcripts.formUnion(turn.transcriptIDs)
            }
            guard (2...13).contains(clips.count) else { continue }
            samples[group.id] = clips
            let parts = Self.refine(Self.partition(clips))
            guard let core = parts.first, core.count >= 2, let center = Voice.mean(core) else { continue }
            // A second substantial, distinct voice cannot be described by a
            // single raw-ID name. Keep its original clips available for review.
            let separate = parts.dropFirst().contains { other in
                guard other.count >= 2, let second = Voice.mean(other) else { return false }
                let score = center.compare(second)
                guard score.p < 0.27 && score.v < 0.46 else { return false }
                if other.count * 3 >= clips.count { return true }
                // Even a minority can identify a second person when several
                // independent phrases agree below the direct-match threshold.
                let mainVotes = Self.corroboratedLeaders(core)
                let otherVotes = Self.corroboratedLeaders(other)
                return !mainVotes.isEmpty && !otherVotes.isEmpty && mainVotes.isDisjoint(with:otherVotes)
            }
            if separate {
                mixed.insert(group.id)
                continue
            }
            guard core.count * 2 > clips.count,
                  let anchor = core.max(by: { center.compare($0.voice).joint < center.compare($1.voice).joint })
            else { continue }
            self.parts.append(Part(id:group.id, all:clips, members:core, center:center,
                                   anchor:anchor, alternative:parts.dropFirst().first?.first))
        }
        parts.sort { $0.id < $1.id }
    }

    private static func corroboratedLeaders(_ clips: [Clip]) -> Set<UUID> {
        var counts = [UUID:Int]()
        for item in clips {
            let all = item.trial.observation.scores
            guard let top = all.max(by: { $0.primary < $1.primary }),
                  top.primary >= 0.30, (top.secondary ?? -1) >= 0.50,
                  distinct(top, among:all, lead:0.065) else { continue }
            counts[top.id,default:0] += 1
        }
        return Set(counts.filter { $0.value >= 2 }.keys)
    }

    /// Average linkage with a floor on every pair. Precompute each comparison
    /// once. Two mutually incompatible voices cannot join through a bridge.
    private static func partition(_ items: [Clip]) -> [[Clip]] {
        let scores = items.map { a in items.map { b in a.voice.compare(b.voice) } }
        var sets = items.indices.map { [$0] }
        while sets.count > 1 {
            var best: (i:Int,j:Int,score:Float)?
            for i in sets.indices {
                for j in sets.indices where i < j {
                    var sum: Float = 0
                    var valid = true
                    for a in sets[i] {
                        for b in sets[j] {
                            let s = scores[a][b]
                            if s.p < 0.16 || s.v < 0.32 ||
                                (items[a].direct != nil && items[b].direct != nil && items[a].direct != items[b].direct) {
                                valid = false
                                break
                            }
                            sum += s.joint
                        }
                        if !valid { break }
                    }
                    let average = sum / Float(sets[i].count * sets[j].count)
                    if valid && average >= 0.38 && average > (best?.score ?? -1) {
                        best = (i,j,average)
                    }
                }
            }
            guard let best else { break }
            let rhs = sets.remove(at:best.j)
            sets[best.i].append(contentsOf:rhs)
        }
        return sets.sorted { lhs,rhs in
            lhs.count == rhs.count ? lhs[0] < rhs[0] : lhs.count > rhs.count
        }.map { indices in indices.map { items[$0] } }
    }

    /// Revisit isolated clips against frozen centers, then recompute the
    /// winning center once. A reassigned clip cannot pull in another clip.
    private static func refine(_ clusters: [[Clip]]) -> [[Clip]] {
        guard let main = clusters.first, main.count >= 3, let center = Voice.mean(main),
              clusters.contains(where: { $0.count == 1 }) else { return clusters }
        let rivals = clusters.dropFirst().filter { $0.count >= 2 }.compactMap(Voice.mean)
        let names = Set(main.compactMap(\.direct))
        var accepted = main
        var rest = [[Clip]]()
        for cluster in clusters.dropFirst() {
            guard cluster.count == 1, let clip = cluster.first,
                  names.isEmpty || (clip.direct.map(names.contains) ?? true) else {
                rest.append(cluster)
                continue
            }
            let comparison = center.compare(clip.voice)
            if comparison.p >= 0.25 && comparison.v >= 0.45 && comparison.joint >= 0.40 &&
                rivals.allSatisfy({ comparison.joint - $0.compare(clip.voice).joint >= 0.085 }) {
                accepted.append(clip)
            } else { rest.append(cluster) }
        }
        return [accepted] + rest
    }

    /// Cardinality of a maximum matching. Greedy strongest-first can discard
    /// a second valid pair if the first clip has two possible partners.
    static func independentPairs(_ adjacent: [[Int]], rightCount: Int) -> Int {
        guard (1...13).contains(rightCount), adjacent.count <= 13 else { return 0 }
        var used = [Int](repeating:-1, count:rightCount)
        func attach(_ left: Int, _ seen: inout Set<Int>) -> Bool {
            for right in adjacent[left] where used.indices.contains(right) && seen.insert(right).inserted {
                let previous = used[right]
                if previous < 0 || attach(previous, &seen) {
                    used[right] = left
                    return true
                }
            }
            return false
        }
        var count = 0
        for i in adjacent.indices {
            var seen = Set<Int>()
            if attach(i, &seen) { count += 1 }
        }
        return count
    }

    private struct Match {
        let part: Part
        let score: VoiceEvidenceScore
        let ambiguous: Bool
        let anchored: Bool
        let supported: Bool
        let stable: Bool

        func prepared(automatic: Bool, hidden: Bool, cluster: UUID?) -> PreparedVoice {
            let suggestion = VoiceprintSuggestion(profileID: score.id, name: score.name ?? "",
                similarity: score.primary, revision: part.anchor.trial.observation.revision,
                verificationSimilarity: score.secondary, needsListening: !automatic, groupSupported: true)
            return PreparedVoice(suggestion:suggestion, automatic:automatic, clip:part.anchor.turn,
                                 reviewCluster:cluster, groupOnly:hidden)
        }
    }

    private static func strength(_ s: VoiceEvidenceScore) -> Float {
        0.35 * s.primary + 0.65 * (s.secondary ?? -1)
    }

    private static func distinct(_ s: VoiceEvidenceScore, among scores: [VoiceEvidenceScore],
                                 lead: Float) -> Bool {
        guard let v = s.secondary else { return false }
        return scores.allSatisfy { rival in
            guard rival.id != s.id else { return true }
            guard let other = rival.secondary else { return s.primary - rival.primary >= 0.10 }
            return s.primary >= rival.primary - 0.05 && v - other >= lead &&
                strength(s) - strength(rival) >= 0.85 * lead
        }
    }

    private static func check(_ part: Part, profiles: [LocalVoiceprintProfile],
                              observed: Set<UUID>) -> Match? {
        func compare(_ voice: Voice) throws -> [VoiceEvidenceScore] {
            try profiles.map { try VoiceEvidenceScore(profile:$0, primary:voice.primary, verification:voice.verifier) }
        }
        guard let scores = try? compare(part.center),
              let best = scores.filter({ $0.secondary != nil }).max(by: { strength($0) < strength($1) }),
              let v = best.secondary else { return nil }
        let id = best.id
        let conflict = !observed.union(part.direct).isSubset(of: [id])
        let clear = distinct(best, among:scores, lead:0.075)
        let ambiguous = conflict || (!clear && v >= 0.54 && best.primary >= 0.30)
        let direct = part.members.filter { $0.direct == id }
        let agreement = part.members.filter { clip in
            let comparisons = clip.trial.observation.scores
            guard let vote = comparisons.first(where: { $0.id == id }),
                  vote.primary >= 0.25, (vote.secondary ?? -1) >= 0.45 else { return false }
            return distinct(vote, among:comparisons, lead:0.045)
        }
        let repeated = part.anchor.trial.observation.repeated.contains(id)
        let supported = !ambiguous && clear && part.covered && !direct.isEmpty &&
            agreement.count >= 2 && agreement.count * 2 >= part.members.count &&
            best.primary >= 0.31 && v >= 0.52
        // Remove the strongest utterance. The remaining voices must still
        // independently favor the same historical identity in both models.
        var stable = false
        if supported, part.members.count >= 3,
           agreement.count * 2 > part.members.count,
           agreement.reduce(0.0, { $0 + $1.trial.observation.speechSeconds }) >= 10,
           let peak = direct.max(by: {
               ($0.trial.observation.direct?.similarity ?? -1) < ($1.trial.observation.direct?.similarity ?? -1)
           }),
           let reduced = Voice.mean(part.members.filter { $0.trial.id != peak.trial.id }),
           let rest = try? compare(reduced), let score = rest.first(where: { $0.id == id }),
           score.primary >= 0.285, (score.secondary ?? -1) >= 0.49 {
            let history = repeated || (agreement.count >= 3 && score.primary >= 0.38 &&
                (score.secondary ?? -1) >= 0.58 && distinct(score, among:rest, lead:0.11))
            stable = history && distinct(score, among:rest, lead:0.065)
        }
        // A pooled suggestion can be reliable even when the microphones
        // never yield a direct single-phrase hit. Verify two disjoint sets.
        // This path can only promote an existing suggestion, not add a name.
        if !ambiguous, part.direct.isEmpty, part.covered, best.primary >= 0.34, v >= 0.56,
           agreement.count >= 3, agreement.count * 2 > part.all.count,
           distinct(best, among:scores, lead:0.095) {
            let ordered = agreement.sorted { $0.trial.source.startMS < $1.trial.source.startMS }
            stable = [0,1].allSatisfy { offset in
                let subset = stride(from:offset, to:ordered.count, by:2).map { ordered[$0] }
                guard let c = Voice.mean(subset), let votes = try? compare(c),
                      let vote = votes.first(where: { $0.id == id }),
                      vote.primary >= 0.29, (vote.secondary ?? -1) >= 0.49 else { return false }
                return distinct(vote, among:votes, lead:0.08)
            }
        }
        return Match(part:part, score:best, ambiguous:ambiguous, anchored:clear && !direct.isEmpty,
                     supported:supported, stable:stable)
    }

    /// Two sets of independent evidence: the acoustic distance between the
    /// subgroups, and enough non-overlapping one-to-one matches across them.
    private static func link(_ a: Match, _ b: Match) -> Float? {
        let x = a.part, y = b.part
        let left = x.anchor.trial, right = y.anchor.trial
        guard left.source.track == right.source.track, left.source.meetingKey == right.source.meetingKey,
              x.anchor.turn.source == y.anchor.turn.source, left.observation.revision == right.observation.revision,
              !a.ambiguous, !b.ambiguous, x.direct.union(y.direct).count <= 1,
              x.covered, y.covered else { return nil }
        let named = a.anchored && b.anchored && a.score.id == b.score.id
        if !named && a.score.id != b.score.id && (a.anchored || b.anchored) { return nil }
        let distance = x.center.compare(y.center)
        // Agreement with a historical profile is not evidence that two
        // acoustic environments belong on a single prefilled row.
        if named {
            guard distance.p >= 0.36, distance.v >= 0.58, distance.joint >= 0.51 else { return nil }
        } else {
            guard distance.p >= 0.29, distance.v >= 0.49, distance.joint >= 0.44 else { return nil }
        }
        for l in x.all {
            for r in y.all {
                let s = l.trial.source, t = r.trial.source
                guard l.trial.id != r.trial.id, min(s.endMS,t.endMS) <= max(s.startMS,t.startMS),
                      Set(l.turn.transcriptIDs).isDisjoint(with:r.turn.transcriptIDs) else { return nil }
            }
        }
        var edges = [[Int]](), strong = [[Int]]()
        for l in x.members {
            var row = [Int](), high = [Int]()
            for (j,r) in y.members.enumerated() {
                if !named && abs(l.trial.source.startMS - r.trial.source.startMS) > 1_800_000 { continue }
                let score = l.voice.compare(r.voice)
                if score.p >= 0.26 && score.v >= 0.46 { row.append(j) }
                if score.p >= 0.32 && score.v >= 0.55 { high.append(j) }
            }
            edges.append(row)
            strong.append(high)
        }
        let count = independentPairs(edges,rightCount:y.members.count)
        let good = independentPairs(strong,rightCount:y.members.count)
        let smaller = min(x.members.count,y.members.count)
        guard count >= (named ? 2 : 3), count * 2 >= smaller,
              good >= 2 || (count >= 4 && distance.joint >= 0.52) else { return nil }
        return distance.joint
    }

    /// Form reciprocal neighborhoods before checking names. A third strong
    /// neighbor that failed the identity checks must still count as a rival.
    /// Admit a multi-way tie only if every pair supports the same tight group.
    private static func neighborhoods(_ checks: [Match], _ result: [String:PreparedVoice]) -> [[Match]] {
        var proposals = [Int:Set<Int>]()
        for i in checks.indices {
            if Task.isCancelled { return [] }
            let a = checks[i].part
            guard result[a.id]?.reviewCluster == nil else { continue }
            let peers = checks.indices.filter { j in
                i != j && a.anchor.turn.source == checks[j].part.anchor.turn.source &&
                    a.anchor.trial.source.track == checks[j].part.anchor.trial.source.track
            }
            let scores = peers.map { a.center.compare(checks[$0].part.center).joint }
            guard let peak = scores.max(), peak >= 0.44 else { continue }
            var near: Set<Int> = [i]
            for (j,value) in zip(peers,scores) where peak - value < 0.055 { near.insert(j) }
            proposals[i] = near
        }
        var clusters = [[Match]]()
        for i in checks.indices {
            guard let ids = proposals[i], ids.count >= 2, ids.min() == i,
                  ids.allSatisfy({ proposals[$0] == ids }) else { continue }
            let set = ids.sorted().map { checks[$0] }
            let samePerson = set.allSatisfy { $0.anchored && $0.score.id == set[0].score.id }
            let threshold: Float = set.count == 2 ? 0.44 : (samePerson ? 0.50 : 0.66)
            let compatible = set.indices.allSatisfy { m in
                set.prefix(m).allSatisfy { (link(set[m], $0) ?? -1) >= threshold }
            }
            if compatible { clusters.append(set) }
        }
        return clusters
    }

    /// Find common speech across fragmented IDs, even when their largest
    /// subgroups disagree. This path is review-only. It requires an existing
    /// independently recognized voice and a complete graph of acoustic links.
    private func linkFragments(_ result: inout [String:PreparedVoice]) {
        let sources = samples.filter { $0.value.contains { $0.direct != nil } }
        guard (3...128).contains(sources.count) else { return }
        let keys = sources.keys.sorted()
        var peers = [String:Set<String>]()
        for i in keys.indices {
            if Task.isCancelled { return }
            guard let a = sources[keys[i]] else { continue }
            for j in 0..<i {
                guard let b = sources[keys[j]], Self.related(a,b) else { continue }
                peers[keys[i],default:[]].insert(keys[j])
                peers[keys[j],default:[]].insert(keys[i])
            }
        }
        for id in keys {
            guard let adjacent = peers[id], adjacent.count >= 2 else { continue }
            let ids = adjacent.union([id])
            guard id == ids.min(), ids.allSatisfy({ peers[$0]?.union([$0]) == ids }) else { continue }
            let anchors = ids.compactMap { result[$0] }.filter { $0.automatic }
            guard let owner = anchors.first?.suggestion.profileID,
                  anchors.allSatisfy({ $0.suggestion.profileID == owner }),
                  ids.allSatisfy({ k in
                      guard let group = sources[k], group.contains(where:{ $0.direct == owner }) else { return false }
                      if let match = result[k], match.visibleName != nil { return match.suggestion.profileID == owner }
                      return true
                  }) else { continue }
            let pending = ids.sorted().filter { result[$0] == nil }
            guard pending.count >= 2 else { continue }
            var chosen = [Clip](), contrasting = [Clip]()
            for k in pending {
                guard let items = sources[k],
                      let main = items.filter({ $0.direct == owner }).max(by: {
                          ($0.trial.observation.direct?.similarity ?? -1) < ($1.trial.observation.direct?.similarity ?? -1)
                      }) else { continue }
                chosen.append(main)
                if let alternative = items.first(where:{ $0.direct != nil && $0.direct != owner }) {
                    contrasting.append(alternative)
                }
            }
            guard chosen.count == pending.count else { continue }
            let bucket = UUID()
            for item in chosen {
                guard var hint = item.trial.observation.direct else { continue }
                hint.needsListening = true
                let others = chosen.filter { $0.trial.id != item.trial.id }
                var voice = PreparedVoice(suggestion:hint, automatic:false, clip:item.turn,
                                          reviewCluster:bucket, groupOnly:true)
                voice.comparisons = (others + contrasting).map(\.turn)
                voice.linkedSamples = Set(chosen.map(\.trial.id))
                voice.conflictingSamples = Set(contrasting.map(\.trial.id))
                result[item.trial.group] = voice
            }
        }
    }

    private static func related(_ a: [Clip], _ b: [Clip]) -> Bool {
        guard let l = a.first, let r = b.first, l.turn.source == r.turn.source,
              l.trial.source.track == r.trial.source.track,
              l.trial.source.meetingKey == r.trial.source.meetingKey,
              l.trial.observation.revision == r.trial.observation.revision,
              !Set(a.compactMap(\.direct)).isDisjoint(with:b.compactMap(\.direct)) else { return false }
        var adjacent = [[Int]]()
        for left in a {
            var row = [Int]()
            for (i,right) in b.enumerated() {
                let x = left.trial.source, y = right.trial.source
                guard left.trial.id != right.trial.id, min(x.endMS,y.endMS) <= max(x.startMS,y.startMS),
                      Set(left.turn.transcriptIDs).isDisjoint(with:right.turn.transcriptIDs) else { return false }
                let sim = left.voice.compare(right.voice)
                if sim.p >= 0.32 && sim.v >= 0.55 { row.append(i) }
            }
            adjacent.append(row)
        }
        return independentPairs(adjacent,rightCount:b.count) >= 2
    }

    func resolve(_ previous: [String:PreparedVoice], profiles: [LocalVoiceprintProfile],
                 observed: [String:Set<UUID>]) -> [String:PreparedVoice] {
        var result = previous.filter { !mixed.contains($0.key) }
        guard let sample = samples.values.first?.first?.trial, samples.count <= 128 else { return result }
        guard !sample.source.meetingKey.isEmpty, samples.values.allSatisfy({
            $0.first?.trial.source.meetingKey == sample.source.meetingKey &&
            $0.first?.trial.observation.revision == sample.observation.revision
        }) else { return [:] }

        // Restrict new decisions to verifiable references outside this meeting.
        guard profiles.allSatisfy({ profile in
            guard let records = profile.records, records.count == profile.vectors.count else { return false }
            return records.allSatisfy { record in
                guard let s = record.source else { return false }
                return !s.meetingKey.isEmpty && s.meetingKey != sample.source.meetingKey
            }
        }) else { return result }

        var checks = [Match]()
        for part in parts {
            if Task.isCancelled { return [:] }
            guard let votes = observed[part.id],
                  let match = Self.check(part, profiles:profiles, observed:votes) else { continue }
            checks.append(match)
        }
        for cluster in Self.neighborhoods(checks, result) {
            let named = cluster.filter { result[$0.part.id]?.visibleName != nil }
            let key = UUID()
            if named.isEmpty {
                for item in cluster {
                    result[item.part.id] = item.prepared(automatic:false, hidden:true, cluster:key)
                }
            } else {
                let id = cluster[0].score.id
                guard cluster.allSatisfy({ $0.score.id == id && $0.supported }),
                      named.allSatisfy({ result[$0.part.id]?.suggestion.profileID == id }) else { continue }
                let promote = cluster.allSatisfy { item in
                    result[item.part.id]?.automatic == true || item.stable
                } && !result.contains { k, match in
                    match.automatic && match.suggestion.profileID == id && !cluster.contains { $0.part.id == k }
                }
                // Never use a review-only association to propagate a name
                // from a prefilled row, or to remove an existing auto match.
                if !promote && (named.count != cluster.count || named.contains { result[$0.part.id]?.automatic == true }) {
                    continue
                }
                for item in cluster {
                    result[item.part.id] = item.prepared(automatic:promote, hidden:false, cluster:key)
                }
            }
        }
        for match in checks where match.stable {
            let id = match.part.id, person = match.score.id
            guard let prior = result[id], !prior.automatic, prior.reviewCluster == nil,
                  prior.visibleName != nil, prior.suggestion.profileID == person,
                  !result.contains(where: { k, other in
                      k != id && other.visibleName != nil && other.suggestion.profileID == person
                  }) else { continue }
            result[id] = match.prepared(automatic:true, hidden:false, cluster:nil)
        }

        // Queue a representative from each side first, then a contrasting
        // clip if available. Only time references travel to the form.
        for item in checks {
            let id = item.part.id
            guard let key = result[id]?.reviewCluster else { continue }
            let others = checks.filter { $0.part.id != id && result[$0.part.id]?.reviewCluster == key }
            let play = others.map { $0.part.anchor.turn } + [item.part.alternative?.turn].compactMap { $0 }
            result[id]?.comparisons = play
        }
        linkFragments(&result)
        return result
    }
}
