import Foundation

/// Playback samples follow speech boundaries, independently of text layout,
/// bookmarks and paragraph length. Never join across a change in attribution.
struct VoiceGroup: Identifiable, Sendable {
    let id: String
    let source: TranscriptAudioSource
    let first: TranscriptDisplayTurn
    var count = 0
    var priorLabel: String? = nil
    var windows: [TranscriptDisplayTurn] = []

    // Kept separate: registration, blind review and automatic names require long clips.
    var shortWindows: [TranscriptDisplayTurn] = []

    var groupingWindows: [TranscriptDisplayTurn] {
        let long = reviewWindows
        return long.count >= 3 ? long : long + shortWindows
    }

    // Prioritize clips near 12 seconds. The start and end of meetings
    // often contain brief interruptions. Keep those available for playback.
    var automatic: [TranscriptDisplayTurn] {
        Array(windows.lazy.filter { $0.attributionStatus == .attributed }.prefix(3))
    }

    // Use the same time-distributed windows for meeting preparation and blind review.
    var reviewWindows: [TranscriptDisplayTurn] {
        let base = automatic
        let choices = windows.sorted { $0.startTime < $1.startTime }.filter { clip in
            clip.attributionStatus == .attributed && !base.contains {
                $0.startTime < clip.endTime + 0.2 && $0.endTime > clip.startTime - 0.2
            }
        }
        let count = min(10, choices.count)
        return base + (0..<count).map { i in
            choices[Int((Double(i) + 0.5) * Double(choices.count) / Double(count))]
        }
    }

    private var playbackAnchors: [TranscriptDisplayTurn] {
        let sorted = windows.filter { $0.attributionStatus == .attributed }.sorted { $0.startTime < $1.startTime }
        guard sorted.count > 3 else { return sorted }
        return [sorted[0], sorted[sorted.count / 2], sorted[sorted.count - 1]]
    }

    static func make(_ entries: [CanonicalTranscriptEntry], excluding unsafe: Set<UUID> = [],
                     preserveAll: Bool = false, names: [String: String] = [:]) -> [VoiceGroup] {
        let people = MeetingSpeakerIdentities(names: names, entries: entries)
        var groups: [String: VoiceGroup] = [:]
        var chain: [CanonicalTranscriptEntry] = []
        var latestEnd: Double = 0
        func finish() {
            defer { chain.removeAll(keepingCapacity: true) }
            guard let first = chain.first, let id = first.speakerID, let last = chain.last,
                  last.endTime - first.startTime >= 1 else { return }
            let end = min(first.startTime + 20, last.endTime)
            let clip = TranscriptDisplayTurn(canonicalEntryID: first.id, correctionID: nil,
                transcriptIDs: chain.flatMap(\.transcriptIDs), startTime: first.startTime, endTime: end,
                text: chain.map(\.text).joined(separator: " "), speakerID: id, source: first.source,
                isHighlighted: false, attributionStatus: first.attributionStatus)
            // The roster is per person, the clip is always per original
            // speaker ID and audio track. Never splice two clusters together.
            if end - first.startTime >= 5 {
                groups[people.representative(id)]?.windows.append(clip)
            } else if first.attributionStatus == .attributed {
                groups[people.representative(id)]?.shortWindows.append(clip)
            }
        }
        for (i, entry) in entries.enumerated() {
            let previousEnd = latestEnd
            if entry.endTime.isFinite { latestEnd = max(latestEnd, entry.endTime) }
            guard let id = entry.speakerID, !entry.transcriptIDs.isEmpty, entry.startTime.isFinite,
                  entry.startTime >= 0, entry.endTime.isFinite, entry.endTime > entry.startTime,
                  entry.endTime < 1e10 else { finish(); continue }
            let person = people.representative(id)
            if groups[person] == nil {
                let first = TranscriptDisplayTurn(canonicalEntryID: entry.id, correctionID: nil,
                    transcriptIDs: entry.transcriptIDs, startTime: entry.startTime, endTime: entry.endTime,
                    text: entry.text, speakerID: id, source: entry.source, isHighlighted: false,
                    attributionStatus: entry.attributionStatus)
                groups[person] = .init(id: person, source: entry.source, first: first)
            }
            groups[person]?.count += entry.transcriptIDs.count
            guard entry.attributionStatus == .attributed || entry.attributionStatus == .manuallyAssigned,
                  entry.sourceEvidence != .possibleEcho, !entry.transcriptIDs.contains(where: unsafe.contains),
                  entry.startTime >= previousEnd - 0.08,
                  i + 1 == entries.count || entries[i+1].startTime >= entry.endTime - 0.08 else {
                finish()
                continue
            }
            if let prev = chain.last, let first = chain.first,
               prev.speakerID != id || prev.source != entry.source ||
               prev.attributionStatus != entry.attributionStatus || entry.startTime - prev.endTime > 0.7 ||
               entry.endTime - first.startTime > 20 {
                finish()
            }
            chain.append(entry)
            if let first = chain.first, entry.endTime - first.startTime >= 10 { finish() }
        }
        finish()
        return groups.values.map { value in
            var group = value
            group.windows.sort {
                let a = abs($0.endTime - $0.startTime - 12)
                let b = abs($1.endTime - $1.startTime - 12)
                return a == b ? $0.startTime < $1.startTime : a < b
            }
            // Prefer the longest available clean short phrases. Bound the
            // extra inference cost even for a meeting with many interruptions.
            group.shortWindows = group.automatic.count >= 3 ? [] : Array(group.shortWindows.sorted {
                let a = $0.endTime - $0.startTime, b = $1.endTime - $1.startTime
                return a == b ? $0.startTime < $1.startTime : a > b
            }.prefix(4))
            if preserveAll { return group }
            let extras = group.automatic + group.playbackAnchors
            var choices = Array(group.windows.prefix(6))
            for clip in extras where !choices.contains(clip) { choices.append(clip) }
            group.windows = choices
            return group
        }.sorted { $0.count == $1.count ? $0.first.startTime < $1.first.startTime : $0.count > $1.count }
    }
}

extension VoiceGroup {
    func skipKey(meeting: UUID) -> String {
        ProjectHash.key("voice-roster-skip", meeting.uuidString, id, first.id.uuidString)
    }
}

/// One form row per recognized person. Keep the underlying IDs and allow the
/// user to split the row before applying a correction.
struct MeetingVoiceRow: Identifiable {
    let groups: [VoiceGroup]
    let match: PreparedVoice?
    var id: String { groups[0].id }
    var suggestedName: String? { match?.visibleName ?? groups[0].priorLabel }
    var automatic: Bool { match?.automatic == true }

    var clips: [TranscriptDisplayTurn] {
        var seen = Set<UUID>()
        let heads = groups.map { $0.windows.first ?? $0.shortWindows.first ?? $0.first }
        let ids = Set(groups.map(\.id))
        let comparisons = (match?.comparisons ?? []).filter { ids.contains($0.speakerID ?? "") }
        let priority = (match.map { [$0.clip] } ?? []) + comparisons + heads
        let available = priority + groups.flatMap(\.windows) + groups.flatMap(\.shortWindows)
        return available.filter { seen.insert($0.id).inserted }
    }

    static func make(groups: [VoiceGroup], names: [String:String], matches: [String:PreparedVoice],
                     skipped: Set<String>, split: Set<String> = []) -> [Self] {
        var buckets: [[VoiceGroup]] = []
        enum Bucket: Hashable {
            case automatic(UUID, String)
            case review(UUID, UUID)
        }
        var positions = [Bucket:Int]()
        for group in groups where names[group.id] == nil && !skipped.contains(group.id) {
            if let match = matches[group.id], group.priorLabel == nil, !split.contains(group.id) {
                let token = match.suggestion.revision
                let name = match.suggestion.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let key: Bucket? = match.automatic && !name.isEmpty
                    ? .automatic(token, name) : match.reviewCluster.map { .review(token, $0) }
                if let key {
                    if let i = positions[key] {
                        buckets[i].append(group)
                        continue
                    }
                    positions[key] = buckets.count
                }
            }
            buckets.append([group])
        }
        let rows = buckets.map { Self(groups: $0, match: $0[0].priorLabel == nil ? matches[$0[0].id] : nil) }
        return rows.filter { !$0.automatic } + rows.filter(\.automatic)
    }
}

struct VoiceRosterDraft: Identifiable {
    let id = UUID()
    let groups: [VoiceGroup]
    let names: [String:String]
    let matches: [String:PreparedVoice]
    let skipped: Set<String>
    let revision: Int
    let libraryRevision: UUID?
    let options: [String]
    var rosterVersion: Int? = nil

    func rows(split: Set<String> = []) -> [MeetingVoiceRow] {
        MeetingVoiceRow.make(groups: groups, names: names, matches: matches, skipped: skipped, split: split)
    }

    func changes(split: Set<String>, edits: [String:String], ignored: Set<String>) -> (names: [String:String], skip: Set<String>) {
        var updates: [String:String] = [:]
        var skip = Set<String>()
        for row in rows(split: split) {
            if ignored.contains(row.id) {
                skip.formUnion(row.groups.map(\.id))
                continue
            }
            let value = edits[row.id] ?? (row.automatic ? row.suggestedName : nil) ?? ""
            let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { for group in row.groups { updates[group.id] = name } }
        }
        return (updates, skip)
    }
}
