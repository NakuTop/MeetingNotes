import Foundation

/// Plans a reversible matching set. Archive order and paired embeddings never change.
struct VoiceSampleBank {
    static let budget = 300.0
    // A storage guard, including reserves. Even 75 minimum-length clips fit in the budget.
    static let archiveLimit = 96
    let indices: [Int]
    let seconds: Double
    let meetings: Int
    let tracks: Int

    static func duration(_ sample: VoiceSampleInfo) -> Double {
        guard sample.seconds.isFinite, sample.seconds > 0 else { return 0 }
        var result = min(20, sample.seconds)
        if let source = sample.source, source.startMS >= 0, source.endMS > source.startMS {
            result = min(result, Double(source.endMS - source.startMS) / 1000)
        }
        return result
    }

    // Signal cleanliness is an ordering hint only. It cannot establish identity.
    static func merit(_ sample: VoiceSampleInfo, meetings: Set<String>, tracks: Set<AudioTrack>) -> Double {
        let clean = sample.quality.map { $0.isFinite ? min(1, max(0, $0)) : 0.7 } ?? 0.7
        var value = 0.60 * clean + 0.15 * min(1, duration(sample) / 12)
        if sample.enhanced { value += 0.10 }
        if let source = sample.source, !source.meetingKey.isEmpty {
            if !meetings.contains(source.meetingKey) { value += 0.10 }
            if !tracks.contains(source.track) { value += 0.05 }
        }
        return value
    }

    init(_ samples: [VoiceSampleInfo]) {
        var chosen = [Int]()
        var meetings = Set<String>()
        var tracks = Set<AudioTrack>()
        var total = 0.0
        let durations = samples.map(Self.duration)
        var remaining = samples.indices.filter { !samples[$0].manual && durations[$0] > 0 }
        while !remaining.isEmpty {
            var best: Int?
            var peak = -1.0
            for i in remaining where total + durations[i] <= Self.budget {
                let value = Self.merit(samples[i], meetings: meetings, tracks: tracks)
                // Preserve earlier enrollment on ties, including across launches.
                if value > peak { peak = value; best = i }
            }
            guard let next = best else { break }
            chosen.append(next)
            total += durations[next]
            let source = samples[next].source
            if let source, !source.meetingKey.isEmpty {
                meetings.insert(source.meetingKey)
                tracks.insert(source.track)
            }
            remaining.removeAll { i in
                if i == next { return true }
                // A single utterance sometimes appears on both the mix and a separate track.
                guard let source, let other = samples[i].source, !source.meetingKey.isEmpty,
                      source.meetingKey == other.meetingKey else { return false }
                return min(source.endMS, other.endMS) > max(source.startMS, other.startMS)
            }
        }
        indices = chosen.sorted()
        seconds = total
        self.meetings = meetings.count
        self.tracks = tracks.count
    }

    static func admits(_ sample: VoiceSampleInfo, to existing: [VoiceSampleInfo]) -> Bool {
        guard existing.lazy.filter({ !$0.manual }).count < archiveLimit else { return false }
        return VoiceSampleBank(existing + [sample]).indices.contains(existing.count)
    }
}

extension VoiceSampleRecord {
    var info: VoiceSampleInfo {
        .init(id: id, source: source, learned: learned,
              enhanced: verifierID == VoiceprintEmbedding.verifierID && verification != nil,
              seconds: seconds, quality: quality)
    }
}

extension LocalVoiceprintProfile {
    var matchingSet: Self {
        guard let records, !records.isEmpty else { return self }
        let selection = VoiceSampleBank(records.map(\.info)).indices
        guard let first = selection.first, selection.count < records.count else { return self }
        var copy = self
        let original = vectors
        copy.embedding = original[first]
        copy.speechSeconds = records[first].seconds
        copy.additionalEmbeddings = selection.dropFirst().map { original[$0] }
        copy.records = selection.map { records[$0] }
        return copy
    }
}

extension VoiceprintProfileSummary {
    var bankDescription: String {
        let active = samples.filter { !$0.manual && !$0.reserve }
        let sources = active.compactMap(\.source)
        let meetings = Set(sources.map(\.meetingKey)).count
        let tracks = Set(sources.map(\.track)).count
        let seconds = active.reduce(0.0) { $0 + VoiceSampleBank.duration($1) }
        var parts = ["\(Int(seconds)) 秒"]
        if meetings > 0 { parts.append("\(meetings) 场") }
        if tracks > 1 { parts.append("\(tracks) 种音轨") }
        return parts.joined(separator: " · ")
    }
}

extension VoiceSampleInfo {
    var typeLabel: String {
        if manual { return "手动样本" }
        if reserve { return "备用" }
        return enhanced ? "双模型" : "单模型"
    }
}

extension VoiceprintProfileSummary {
    func references(excluding meeting: UUID?) -> [VoiceSampleInfo] {
        guard let meeting else { return [] }
        let key = ProjectHash.key("voice-source", meeting.uuidString)
        let others = samples.filter {
            guard !$0.manual, let s = $0.source else { return false }
            return !s.meetingKey.isEmpty && s.meetingKey != key
        }
        return VoiceSampleBank(others).indices.map { others[$0] }
    }
}
