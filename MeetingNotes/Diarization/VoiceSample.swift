import Foundation

struct VoiceSampleSource: Codable, Equatable, Sendable {
    let meetingKey: String
    let track: AudioTrack
    let startMS: Int
    let endMS: Int

    init(meetingID: UUID, track: AudioTrack, start: Double, end: Double) {
        meetingKey = ProjectHash.key("voice-source", meetingID.uuidString)
        self.track = track
        startMS = Int((start * 1000).rounded())
        endMS = Int((min(end, start + 20) * 1000).rounded())
    }

    func sameClip(as other: Self) -> Bool {
        guard meetingKey == other.meetingKey, track == other.track else { return false }
        let overlap = min(endMS, other.endMS) - max(startMS, other.startMS)
        return overlap > 0 && Double(overlap) >= Double(min(endMS - startMS, other.endMS - other.startMS)) * 0.85
    }
}

/// Parallel metadata is optional for pre-1.5 archives. The verification vector
/// always belongs to the same sample as the WeSpeaker vector at that index.
struct VoiceSampleRecord: Codable, Sendable {
    let id: UUID
    let source: VoiceSampleSource?
    let learned: Date
    let seconds: Double
    let verifierID: String?
    let verification: [Float]?
    var quality: Double? = nil
}

struct VoiceSampleInfo: Identifiable, Equatable, Sendable {
    let id: UUID
    let source: VoiceSampleSource?
    let learned: Date
    let enhanced: Bool
    var manual = false
    var seconds: Double = 0
    var quality: Double? = nil
    var reserve = false
}

extension LocalVoiceprintProfile {
    var vectors: [[Float]] { [embedding] + (additionalEmbeddings ?? []) }

    mutating func migrateSamples() {
        guard records == nil else { return }
        records = vectors.map { _ in
            VoiceSampleRecord(id: UUID(), source: nil, learned: createdAt, seconds: speechSeconds,
                              verifierID: nil, verification: nil)
        }
    }

    mutating func removeSample(at index: Int) {
        var remaining = vectors
        remaining.remove(at: index)
        records?.remove(at: index)
        if let first = remaining.first {
            embedding = first
            speechSeconds = records?.first?.seconds ?? speechSeconds
            additionalEmbeddings = Array(remaining.dropFirst())
        }
    }
}

extension LocalVoiceprintProfile {
    /// Only positively sourced references from other meetings are eligible.
    /// Copy before filtering so a test cannot change enrollment or its order.
    func outside(_ meeting: UUID) -> Self? {
        guard let records, records.count == vectors.count else { return nil }
        let target = ProjectHash.key("voice-source", meeting.uuidString)
        var copy = self
        copy.reviewClips = nil
        for i in records.indices.reversed() {
            if let source = records[i].source, !source.meetingKey.isEmpty, source.meetingKey != target { continue }
            guard copy.vectors.count > 1 else { return nil }
            copy.removeSample(at: i)
        }
        return copy
    }
}
