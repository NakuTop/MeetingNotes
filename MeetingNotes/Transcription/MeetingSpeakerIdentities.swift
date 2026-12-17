import Foundation

/// A meeting-local, reversible view of explicit names. Never infer identity from
/// a numbered badge, partial label, recognition suggestion or another meeting.
struct MeetingSpeakerIdentities: Sendable {
    private var byName: [String: String] = [:]
    private var aliases: [String: String] = [:]

    init(names: [String: String], activeIDs: Set<String>) {
        // Stable even when SwiftData returns names in a different order. An
        // inactive name left after restoring automatic attribution cannot win.
        for id in names.keys.filter(activeIDs.contains).sorted(by: Self.precedes) {
            guard let name = names[id].map(Self.key), !name.isEmpty else { continue }
            if let first = byName[name] {
                aliases[id] = first
            } else {
                byName[name] = id
            }
        }
    }

    init(names: [String: String], entries: [CanonicalTranscriptEntry]) {
        self.init(names: names, activeIDs: names.isEmpty ? [] : Set(entries.lazy.compactMap(\.speakerID)))
    }

    @MainActor init(meeting: MeetingRecord) {
        self.init(names: meeting.speakerDisplayNames,
                  activeIDs: Set(meeting.transcripts.lazy.filter(\.isFinal).compactMap(\.speakerID)))
    }

    private static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func precedes(_ a: String, _ b: String) -> Bool {
        let order = a.compare(b, options: .numeric)
        return order == .orderedSame ? a < b : order == .orderedAscending
    }

    var hasAliases: Bool { !aliases.isEmpty }

    func id(forName name: String) -> String? { byName[Self.key(name)] }

    func representative(_ id: String) -> String { aliases[id] ?? id }

    func members(of id: String) -> Set<String> {
        let first = representative(id)
        var result: Set<String> = [first]
        for (other, target) in aliases where target == first { result.insert(other) }
        return result
    }
}
