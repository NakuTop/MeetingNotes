import Foundation

struct FamiliarVoice: Identifiable, Sendable {
    let speakerID: String
    let matches: [TranscriptDisplayTurn]
    let suggestion: VoiceprintSuggestion
    var id: String { speakerID }
    var meetingRevision: Int?
    var supportedIDs: Set<UUID> = []
    var extended = false

    func selected(_ confirmed: Set<UUID>) -> [TranscriptDisplayTurn] {
        matches.filter { !supportedIDs.contains($0.id) || confirmed.contains($0.id) }
    }

    func rejectionKey(meeting: UUID) -> String {
        ProjectHash.key(meeting.uuidString, speakerID, suggestion.profileID.uuidString,
                        matches.first?.id.uuidString ?? "")
    }

    static func decide(_ votes: [(TranscriptDisplayTurn, VoiceprintSuggestion)], expected: Int) -> FamiliarVoice? {
        guard let first = votes.first, let speaker = first.0.speakerID,
              votes.count >= min(2, expected), expected > 1 || !first.1.needsListening,
              expected > 1 || first.1.similarity >= 0.88 ||
                  (first.1.similarity >= 0.80 && (first.1.verificationSimilarity ?? -1) >= 0.86),
              votes.allSatisfy({ $0.0.speakerID == speaker && $0.1.profileID == first.1.profileID &&
                                  $0.1.revision == first.1.revision }) else { return nil }
        var suggestion = first.1
        suggestion.needsListening = votes.contains { $0.1.needsListening }
        let supported = Set(votes.compactMap { $0.1.groupSupported ? $0.0.id : nil })
        guard votes.count - supported.count >= min(2, expected) else { return nil }
        suggestion.groupSupported = !supported.isEmpty
        return .init(speakerID: speaker, matches: votes.map(\.0), suggestion: suggestion, supportedIDs: supported)
    }
}

extension VoiceprintClipReader {
    // Stream each track once, even for a long meeting with many speakers.
    func scan(meetingID: UUID, track: AudioTrack, turns: [TranscriptDisplayTurn],
              library: LocalVoiceprintLibrary, extended: Bool = false) async throws -> [UUID: VoiceprintSuggestion] {
        try await scanEvidence(meetingID: meetingID, track: track, turns: turns,
                               library: library, extended: extended).matches
    }

    func scanEvidence(meetingID: UUID, track: AudioTrack, turns: [TranscriptDisplayTurn],
                      library: LocalVoiceprintLibrary, extended: Bool = true, includeShort: Bool = false) async throws
        -> (matches: [UUID:VoiceprintSuggestion], trials: [VoiceTrial]) {
        guard !turns.isEmpty else { return ([:], []) }
        guard turns.allSatisfy({ $0.startTime >= 0 && $0.endTime < 1e10 && $0.startTime < $0.endTime }) else {
            throw VoiceprintError.poorAudio
        }
        var remaining = turns.sorted { $0.startTime > $1.startTime }
        var active: [TranscriptDisplayTurn] = []
        var audio: [UUID: [Float]] = [:]
        var suggestions: [UUID: VoiceprintSuggestion] = [:]
        var trials: [VoiceTrial] = []
        var shortTrials: [VoiceTrial] = []
        var phrases = ShortVoicePhrases(includeShort && extended ? turns : [])
        let chunks = try await reader.chunks(meetingID: meetingID, track: track,
            intersecting: turns.map { $0.startTime..<$0.endTime })
        for try await chunk in chunks {
            try Task.checkCancellation()
            guard chunk.startingAt >= 0, chunk.startingAt < 1e10 else { throw VoiceprintError.poorAudio }
            let base = Int((chunk.startingAt * 16000).rounded())
            let limit = base + chunk.samples.count
            while let turn = remaining.last, turn.startTime * 16000 < Double(limit) {
                active.append(remaining.removeLast())
            }
            var next: [TranscriptDisplayTurn] = []
            for turn in active {
                let start = Int((turn.startTime * 16000).rounded())
                let stop = min(start + 320000, Int((turn.endTime * 16000).rounded()))
                let cursor = start + (audio[turn.id]?.count ?? 0)
                guard base <= cursor, cursor < limit, cursor < stop else { audio[turn.id] = nil; continue }
                audio[turn.id, default: []].append(contentsOf: chunk.samples[(cursor-base)..<(min(limit,stop)-base)])
                if stop > limit { next.append(turn); continue }
                guard let samples = audio.removeValue(forKey: turn.id) else { continue }
                do {
                    let short = turn.endTime - turn.startTime < 5
                    let observation: VoiceObservation?
                    if short {
                        guard includeShort, extended, turn.attributionStatus == .attributed,
                              turn.sourceEvidence != .possibleEcho, samples.count >= 16_000 else { continue }
                        observation = try await library.observeForGrouping(samples: samples, excludingMeeting: meetingID)
                    } else {
                        observation = try await library.observe(samples: samples, excludingMeeting: extended ? meetingID : nil)
                    }
                    guard let observation else { continue }
                    if !short, var direct = observation.direct {
                        if extended { direct.independentAnchor = observation.isRosterAnchor(direct) }
                        suggestions[turn.id] = direct
                    }
                    if extended, let speaker = turn.speakerID, turn.attributionStatus == .attributed {
                        let source = VoiceSampleSource(meetingID: meetingID, track: track,
                                                       start: turn.startTime, end: turn.endTime)
                        var trial = VoiceTrial(id: turn.id, group: speaker, source: source, observation: observation)
                        if short {
                            if let combined = phrases.append(samples, for: turn, speaker: speaker) {
                                do {
                                    trial.phraseCheck = try await library.observePhrases(combined, excluding: meetingID)
                                } catch is CancellationError { throw CancellationError() }
                                catch VoiceprintError.staleOperation { throw VoiceprintError.staleOperation }
                                catch { /* No fallback match if either model cannot verify the combined speech. */ }
                            }
                            shortTrials.append(trial)
                        } else { trials.append(trial) }
                    }
                } catch VoiceprintError.poorAudio { continue }
                catch VoiceprintError.multipleSpeakers { continue }
                catch VoiceprintError.incompatibleModel { continue }
            }
            active = next
            if active.isEmpty && remaining.isEmpty { break }
        }
        try Task.checkCancellation()
        if extended { suggestions.merge(VoiceConsensus.additions(trials)) { current, _ in current } }
        return (suggestions, trials + shortTrials)
    }
}

extension VoiceObservation {
    // Repeated, sourced external references and a clear lead in both models
    // can support a display hint. This does not grant enrollment permission.
    func isRosterAnchor(_ direct: VoiceprintSuggestion) -> Bool {
        guard repeated.contains(direct.profileID), !direct.groupSupported, direct.revision == revision,
              speechSeconds >= 4, let second = direct.verificationSimilarity,
              direct.similarity >= 0.55, second >= 0.67 else { return false }
        return scores.allSatisfy { rival in
            if rival.id == direct.profileID { return true }
            guard let other = rival.secondary else { return direct.similarity - rival.primary >= 0.14 }
            return direct.similarity - rival.primary >= 0.08 && second - other >= 0.12
        }
    }
}

struct PreparedVoice: Sendable {
    let suggestion: VoiceprintSuggestion
    let automatic: Bool
    let clip: TranscriptDisplayTurn

    var reviewCluster: UUID? = nil
    var groupOnly = false
    var comparisons: [TranscriptDisplayTurn] = []
    // Per-clip hints never become a raw speaker's visible name or default.
    var replay: [UUID:Range<Double>] = [:]
    var located: Set<UUID> { Set(replay.keys) }
    var linkedSamples: Set<UUID> = []
    var conflictingSamples: Set<UUID> = []
    var visibleName: String? { groupOnly ? nil : suggestion.name }

    /// Never promote a contextual vote, a single clip, a split group, or
    /// conflicting identities. Keep a lone direct match for explicit review.
    static func choose(_ windows: [TranscriptDisplayTurn], matches: [UUID: VoiceprintSuggestion]) -> Self? {
        let direct = windows.compactMap { turn -> (TranscriptDisplayTurn, VoiceprintSuggestion)? in
            guard turn.attributionStatus == .attributed, turn.sourceEvidence != .possibleEcho,
                  let match = matches[turn.id], !match.groupSupported else { return nil }
            return (turn, match)
        }
        guard let best = direct.max(by: { $0.1.similarity < $1.1.similarity }),
              let id = best.0.speakerID,
              direct.allSatisfy({ $0.0.speakerID == id && $0.0.source == best.0.source &&
                  $0.1.revision == best.1.revision && $0.1.profileID == best.1.profileID }) else { return nil }
        func independentCount(_ accepts: (VoiceprintSuggestion) -> Bool) -> Int {
            var end = -Double.infinity
            var ids = Set<UUID>()
            for (clip, vote) in direct.sorted(by: { $0.0.endTime < $1.0.endTime }) where accepts(vote) {
                guard clip.startTime >= end, clip.endTime - clip.startTime >= 5,
                      ids.insert(clip.id).inserted else { continue }
                end = clip.endTime
            }
            return ids.count
        }
        let strong = independentCount { !$0.needsListening && $0.similarity >= 0.80 &&
            ($0.verificationSimilarity ?? -1) >= 0.70 }
        let anchors = independentCount { $0.independentAnchor }
        let reliable = (strong >= 2 || anchors >= 3) && direct.count * 2 >= windows.count
        return Self(suggestion: best.1, automatic: reliable, clip: best.0)
    }
}

extension PreparedVoice {
    // Average features *within* each model after finding the largest mutually
    // consistent neighborhood. Only independently matched clips can corroborate
    // a centroid. Nothing from this temporary comparison is enrolled.
    static func pooled(_ windows: [TranscriptDisplayTurn], trials: [VoiceTrial],
                       profiles: [LocalVoiceprintProfile]) throws -> Self? {
        guard let first = trials.first, trials.count >= 2, trials.count <= 13, !profiles.isEmpty,
              Set(trials.map(\.id)).count == trials.count,
              trials.allSatisfy({ t in
                  t.group == first.group && t.source.track == first.source.track &&
                  t.source.meetingKey == first.source.meetingKey && t.observation.revision == first.observation.revision &&
                  windows.contains { $0.id == t.id && $0.speakerID == first.group &&
                      $0.attributionStatus == .attributed && $0.sourceEvidence != .possibleEcho }
              }) else { return nil }
        var eligible: [VoiceTrial] = []
        for t in trials.sorted(by: { $0.source.endMS < $1.source.endMS }) {
            guard t.source.startMS >= (eligible.last?.source.endMS ?? 0),
                  t.source.endMS - t.source.startMS >= 5000, t.observation.speechSeconds >= 4,
                  t.observation.primary.count == 256, t.observation.secondary?.count == 192 else { continue }
            eligible.append(t)
        }
        let supporting = eligible.map { anchor in
            eligible.filter { other in
                guard let a = anchor.observation.secondary, let b = other.observation.secondary else { return false }
                return VoiceprintQuality.similarity(anchor.observation.primary, other.observation.primary) >= 0.30 &&
                       VoiceprintQuality.similarity(a,b) >= 0.54
            }
        }.max { $0.count < $1.count } ?? []
        guard supporting.count >= 2, supporting.count * 2 > trials.count else { return nil }
        func center(_ vectors: [[Float]], size: Int) throws -> [Float] {
            var total = [Float](repeating: 0, count: size)
            for vector in vectors {
                for i in total.indices { total[i] += vector[i] }
            }
            return try VoiceprintQuality.normalized(total, dimensions: size)
        }
        let primary = try center(supporting.map(\.observation.primary), size: 256)
        let secondary = try center(supporting.compactMap(\.observation.secondary), size: 192)
        let scores = try profiles.map { try VoiceEvidenceScore(profile: $0, primary: primary, verification: secondary) }
        guard let match = LocalVoiceprintLibrary.directMatch(candidates: profiles, scores: scores,
                                                              token: first.observation.revision),
              let verification = match.verificationSimilarity,
              trials.compactMap(\.observation.direct).allSatisfy({ $0.profileID == match.profileID }) else { return nil }

        // Test the individual clips too. A pooled vector may look convincing
        // even for a mixed cluster. A rival winning a clear vote vetoes it.
        let votes = supporting.filter { trial in
            guard let own = trial.observation.scores.first(where: { $0.id == match.profileID }),
                  let second = own.secondary, own.primary >= 0.32, second >= 0.52 else { return false }
            return trial.observation.scores.allSatisfy { rival in
                if rival.id == own.id { return true }
                guard let other = rival.secondary else { return own.primary - rival.primary >= 0.10 }
                return second - other >= 0.07 && own.primary >= rival.primary - 0.05 &&
                    0.35 * (own.primary - rival.primary) + 0.65 * (second - other) >= 0.075
            }
        }
        guard votes.count >= 2, votes.count * 2 > trials.count else { return nil }
        let representative = votes.max {
            VoiceprintQuality.similarity($0.observation.primary, primary) < VoiceprintQuality.similarity($1.observation.primary, primary)
        }
        guard let clip = windows.first(where: { $0.id == representative?.id }) else { return nil }
        let repeated = first.observation.repeated.contains(match.profileID)
        let strong = votes.count >= (repeated ? 2 : 3) && votes.count * 3 >= trials.count * 2 &&
            match.similarity >= 0.44 && verification >= 0.65 &&
            (trials.contains { $0.observation.direct?.profileID == match.profileID } || votes.count >= 4)
        return Self(suggestion: match, automatic: strong, clip: clip)
    }
}

/// Meeting-local clustering after diarization. Grouping, offering a name and
/// using a name on the timeline have deliberately different requirements.
enum MeetingVoiceAnalysis {
    private struct Support {
        let trial: VoiceTrial
        let clip: TranscriptDisplayTurn
        let score: VoiceEvidenceScore
        let canSuggest: Bool
    }

    // A short window has no independent verifier. Require a larger primary
    // lead than for long windows, especially near the one-second boundary.
    private static func support(_ trial: VoiceTrial, clip: TranscriptDisplayTurn) -> Support? {
        let obs = trial.observation
        let duration = clip.endTime - clip.startTime
        guard duration >= 1, duration <= 20, obs.primary.count == 256,
              obs.speechSeconds >= min(4, max(1, duration * 0.6)),
              clip.attributionStatus == .attributed, clip.sourceEvidence != .possibleEcho,
              clip.speakerID == trial.group else { return nil }
        let short = duration < 5
        let candidates = obs.scores.compactMap { score -> Support? in
            guard score.name != nil else { return nil }
            let other = obs.scores.filter { $0.id != score.id }
            let lead = score.primary - (other.map(\.primary).max() ?? -1)
            if short {
                guard score.primary >= (duration < 1.5 ? 0.68 : 0.57), lead >= 0.12 else { return nil }
                return Support(trial: trial, clip: clip, score: score,
                               canSuggest: score.primary >= 0.68 && lead >= 0.16)
            }
            guard obs.secondary?.count == 192, let secondary = score.secondary,
                  score.primary >= 0.34, secondary >= 0.54,
                  other.allSatisfy({ rival in
                      guard let second = rival.secondary else { return score.primary - rival.primary >= 0.10 }
                      return score.primary >= rival.primary - 0.04 && secondary - second >= 0.08 &&
                          0.35 * (score.primary - rival.primary) + 0.65 * (secondary - second) >= 0.085
                  }) else { return nil }
            return Support(trial: trial, clip: clip, score: score,
                           canSuggest: score.primary >= 0.40 && secondary >= 0.60 && lead >= 0.06)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    // Complete linkage prevents A≈B and B≈C from merging a dissimilar A and C.
    private static func compatible(_ a: Support, _ b: Support) -> Bool {
        let x = a.trial, y = b.trial
        guard x.id != y.id, a.score.id == b.score.id,
              x.source.meetingKey == y.source.meetingKey, x.source.track == y.source.track,
              a.clip.source == b.clip.source, x.observation.revision == y.observation.revision,
              min(x.source.endMS, y.source.endMS) <= max(x.source.startMS, y.source.startMS) else { return false }
        let similarity = VoiceprintQuality.similarity(x.observation.primary, y.observation.primary)
        if let p = x.observation.secondary, let q = y.observation.secondary {
            return similarity >= 0.40 && VoiceprintQuality.similarity(p, q) >= 0.60
        }
        return similarity >= 0.60
    }

    // One dual-model comparison of distinct phrases, not a collection of
    // independent votes. It may offer a replay, never an automatic name.
    private static func phraseMatch(_ clips: [TranscriptDisplayTurn], batch: [VoiceTrial]) -> PreparedVoice? {
        guard batch.count >= 2, batch.count == clips.count,
              Set(clips.map(\.id)) == Set(batch.map(\.id)),
              let combined = batch.compactMap(\.phraseCheck).first,
              combined.revision == batch.first?.observation.revision,
              batch.indices.allSatisfy({ i in
                  batch.prefix(i).allSatisfy {
                      VoiceprintQuality.similarity($0.observation.primary, batch[i].observation.primary) >= 0.35
                  }
              }),
              combined.speechSeconds >= 5, var direct = combined.direct,
              direct.revision == combined.revision, direct.similarity >= 0.50,
              let second = direct.verificationSimilarity, second >= 0.75,
              combined.scores.allSatisfy({ rival in
                  guard rival.id != direct.profileID else { return true }
                  guard let other = rival.secondary else { return direct.similarity - rival.primary >= 0.12 }
                  return second - other >= 0.15 &&
                      0.35 * (direct.similarity - rival.primary) + 0.65 * (second - other) >= 0.15
              }), let clip = clips.first else { return nil }
        guard stableVerifier(profile: direct.profileID,
                             windows: [combined.scores] + combined.phraseWindows.map(\.scores)) else { return nil }
        direct.groupSupported = true
        direct.needsListening = true
        direct.independentAnchor = false
        return PreparedVoice(suggestion: direct, automatic: false, clip: clip)
    }

    // Overlapping windows can veto a hint, never add votes. A competing
    // speaker can become prominent at one end without overtaking the winner.
    // Use the same verifier separation as an independent roster anchor.
    static func stableVerifier(profile: UUID, windows: [[VoiceEvidenceScore]]) -> Bool {
        guard !windows.isEmpty else { return false }
        var range = [UUID:(low: Float, high: Float)]()
        for scores in windows {
            guard let score = scores.first(where: { $0.id == profile })?.secondary,
                  score >= 0.75 else { return false }
            let other = scores.filter { $0.id != profile }.compactMap(\.secondary).max()
            if let other {
                guard score - other >= 0.20 else { return false }
            } else if score < 0.86 { return false }
            for person in scores {
                guard let value = person.secondary else { continue }
                let prior = range[person.id] ?? (low: value, high: value)
                let low = min(prior.low, value), high = max(prior.high, value)
                if high >= 0.60 && high - low >= 0.12 { return false }
                range[person.id] = (low, high)
            }
        }
        return true
    }

    static func analyze(groups: [VoiceGroup], trials: [VoiceTrial], matches: [UUID:VoiceprintSuggestion],
                        pooled: [String:PreparedVoice], profiles: [LocalVoiceprintProfile] = [],
                        continuous: [ContinuousVoiceScan] = []) -> [String:PreparedVoice] {
        var results = [String:PreparedVoice]()
        let batches = Dictionary(grouping: trials, by: \.group)
        let fragments = profiles.isEmpty ? nil : MeetingVoiceFragments(groups: groups, batches: batches)
        var clusters = [UUID:[[Support]]]()
        // Keep all individual vetoes, including strong short-turn matches.
        var observed = [String:Set<UUID>]()
        for group in groups where group.priorLabel == nil {
            let windows = group.groupingWindows
            guard let source = windows.first?.source, windows.allSatisfy({ $0.source == source }) else { continue }
            let batch = batches[group.id] ?? []
            guard Set(batch.map(\.id)).count == batch.count,
                  Set(batch.map(\.observation.revision)).count <= 1,
                  Set(batch.map(\.source.meetingKey)).count <= 1,
                  Set(batch.map(\.source.track)).count <= 1 else { continue }
            let evidence = batch.compactMap { t -> Support? in
                guard let clip = windows.first(where: { $0.id == t.id }) else { return nil }
                return support(t, clip: clip)
            }
            let long = windows.filter { $0.endTime - $0.startTime >= 5 }
            let base = long.isEmpty
                ? phraseMatch(windows, batch: batch)
                : pooled[group.id] ?? PreparedVoice.choose(long, matches: matches)
            // Neither a centroid nor a short turn can resolve contradictory identities.
            var winners = Set(evidence.map(\.score.id))
            for clip in long {
                if let vote = matches[clip.id], !vote.groupSupported { winners.insert(vote.profileID) }
            }
            if let base { winners.insert(base.suggestion.profileID) }
            observed[group.id] = winners
            guard winners.count == 1 else { continue }
            if let base { results[group.id] = base }
            guard base?.automatic != true, let best = evidence.max(by: { $0.score.primary < $1.score.primary }),
                  let name = best.score.name, evidence.count * 2 > batch.count,
                  evidence.indices.allSatisfy({ i in evidence.prefix(i).allSatisfy { compatible(evidence[i], $0) } })
            else { continue }
            if base == nil {
                // Only two independent, unambiguous votes can reveal a new
                // suggestion. A grouping-only hit never prefills a text field.
                let confident = evidence.filter(\.canSuggest)
                let propose = !long.isEmpty && confident.contains(where: { $0.score.secondary != nil }) &&
                    confident.count >= 2 && confident.count * 2 > batch.count &&
                    confident.reduce(0.0, { $0 + $1.trial.observation.speechSeconds }) >= 5
                let hint = VoiceprintSuggestion(profileID: best.score.id, name: name,
                    similarity: best.score.primary, revision: best.trial.observation.revision,
                    verificationSimilarity: best.score.secondary, needsListening: true, groupSupported: true)
                results[group.id] = PreparedVoice(suggestion: hint, automatic: false,
                                                  clip: best.clip, groupOnly: !propose)
            }
            // Retain a different review row for groups without a presentable
            // name. Never attach those to an automatic or prefilled row.
            let key = best.score.id
            let possible = (clusters[key] ?? []).filter { members in
                guard let leader = members.first,
                      results[leader.trial.group]?.groupOnly == results[group.id]?.groupOnly else { return false }
                return members.allSatisfy { member in evidence.allSatisfy { compatible(member, $0) } }
            }
            if possible.count == 1, let head = possible.first?.first,
               let index = clusters[key]?.firstIndex(where: { $0.first?.trial.id == head.trial.id }) {
                results[group.id]?.reviewCluster = head.trial.id
                results[head.trial.group]?.reviewCluster = head.trial.id
                clusters[key]?[index].append(contentsOf: evidence)
            } else if possible.isEmpty {
                clusters[key, default: []].append(evidence)
            }
        }
        let initial = results.filter { !$0.value.groupOnly || $0.value.reviewCluster != nil }
        guard let fragments else { return initial }
        let previous = MeetingVoicePolicy.resolve(groups: groups, batches: batches, initial: initial,
                                                  profiles: profiles, observed: observed)
        let baseline = fragments.resolve(previous, profiles: profiles, observed: observed)
        return ContinuousVoiceDecision.resolve(baseline, scans:continuous, groups:groups,
                                               trials:trials, profiles:profiles)
    }
}

extension VoiceprintClipReader {
    func prepareRoster(meetingID: UUID, groups: [VoiceGroup], tracks: [AudioTrack:[TranscriptDisplayTurn]],
                       library: LocalVoiceprintLibrary,
                       timeline: [AudioTrack:[ContinuousVoiceScan.Region]] = [:],
                       preview: (@Sendable ([String:PreparedVoice]) async -> Void)? = nil) async throws
        -> (matches: [String:PreparedVoice], partial: Bool) {
        var votes = [UUID:VoiceprintSuggestion]()
        var trials = [VoiceTrial]()
        var pooled = [String:PreparedVoice]()
        var partial = false
        // Reuse only this operation's validated track manifests. Each stream
        // still checks the manifest and revalidates every CAF it opens.
        let reader = forScan()
        for track in AudioTrack.allCases where tracks[track] != nil || timeline[track] != nil {
            let turns = tracks[track] ?? []
            try Task.checkCancellation()
            do {
                let found = try await reader.scanEvidence(meetingID: meetingID, track: track, turns: turns,
                                                   library: library, includeShort: true)
                let long = turns.filter { $0.endTime - $0.startTime >= 5 }
                let ids = Set(long.map(\.id))
                let comparable = try await library.pooledMatches(for: meetingID, turns: long,
                                                                 trials: found.trials.filter { ids.contains($0.id) })
                pooled.merge(comparable) { first, _ in first }
                votes.merge(found.matches) { first, _ in first }
                trials.append(contentsOf: found.trials)
            } catch is CancellationError { throw CancellationError() }
            catch VoiceprintError.staleOperation { throw VoiceprintError.staleOperation }
            catch { partial = true }
        }
        let initial = try await library.resolveMeetingRoster(meeting:meetingID, groups:groups,
            trials:trials, votes:votes, pooled:pooled)
        try Task.checkCancellation()
        guard !timeline.isEmpty,
              let scope = ContinuousVoiceScan.Scope(matches:initial, groups:groups, trials:trials),
              try await library.canSeparateVoices(excluding:meetingID) else { return (initial, partial) }

        if let preview { await preview(initial) }
        var continuous = [ContinuousVoiceScan]()
        for track in AudioTrack.allCases {
            guard let regions = timeline[track], !regions.isEmpty else { continue }
            try Task.checkCancellation()
            do {
                continuous.append(try await reader.scanContinuous(meetingID:meetingID,track:track,
                    regions:regions,library:library,scope:scope))
            } catch is CancellationError { throw CancellationError() }
            catch VoiceprintError.staleOperation { throw VoiceprintError.staleOperation }
            catch { partial = true }
        }
        try Task.checkCancellation()
        // Reuse exactly the initial roster instead of rerunning fragment
        // clustering and pairwise comparisons when the scan completes.
        let result = try await library.refineMeetingRoster(meeting:meetingID, groups:groups,
            trials:trials, initial:initial, continuous:continuous)
        return (result, partial)
    }
}


/// One bounded, in-memory recheck of a fragmented speaker. Include only
/// independent clean phrases from the same original number and channel.
/// Keep per-phrase evidence separate and never manufacture an audio source.
private struct ShortVoicePhrases {
    private var expected = [String:[UUID]]()
    private var pieces = [String:[[Float]]]()
    private var frames = 0

    init(_ turns: [TranscriptDisplayTurn]) {
        for (speaker, batch) in Dictionary(grouping: turns, by: { $0.speakerID ?? "" }) {
            guard !speaker.isEmpty, (2...4).contains(batch.count) else { continue }
            let clips = batch.sorted { $0.startTime < $1.startTime }
            let lengths = clips.map { $0.endTime - $0.startTime }
            let duration = lengths.reduce(0,+)
            guard duration >= 6, duration <= 20, lengths.allSatisfy({ $0 >= 1 && $0 < 5 && $0 <= duration * 0.60 }),
                  clips.allSatisfy({ $0.source == clips[0].source && $0.attributionStatus == .attributed &&
                                       $0.sourceEvidence != .possibleEcho }),
                  zip(clips, clips.dropFirst()).allSatisfy({ $0.endTime <= $1.startTime }),
                  Set(clips.flatMap(\.transcriptIDs)).count == clips.reduce(0, { $0 + $1.transcriptIDs.count })
            else { continue }
            expected[speaker] = clips.map(\.id)
        }
    }

    mutating func append(_ samples: [Float], for clip: TranscriptDisplayTurn, speaker: String) -> [Float]? {
        guard let order = expected[speaker] else { return nil }
        let stored = pieces[speaker] ?? []
        guard stored.count < order.count, order[stored.count] == clip.id,
              frames + samples.count <= 16_000 * 120,
              !stored.contains(samples) else {
            frames -= stored.reduce(0, { $0 + $1.count })
            pieces[speaker] = nil
            expected[speaker] = nil
            return nil
        }
        if stored.count + 1 < order.count {
            frames += samples.count
            pieces[speaker, default: []].append(samples)
            return nil
        }
        frames -= stored.reduce(0, { $0 + $1.count })
        pieces[speaker] = nil
        expected[speaker] = nil
        let combined = stored.flatMap { $0 } + samples
        return (96_000...320_000).contains(combined.count) ? combined : nil
    }
}
