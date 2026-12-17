import Foundation

struct VoiceReviewMeeting: Identifiable, Equatable {
    let id: UUID
    let startedAt: Date
    let title: String
    var key: String { ProjectHash.key("voice-source", id.uuidString) }
}

struct VoiceReviewClip: Identifiable, Equatable {
    let id: UUID
    let source: VoiceSampleSource
    let group: String
    let automatic: Bool
    var prediction: UUID?
    var groupSupported = false
    var alternatives: [UUID] = []
}

enum VoiceJudgment: Hashable {
    case known(UUID), other
}

struct VoiceReviewStats: Equatable {
    var correct = 0
    var wrong = 0
    var missing = 0
    var outside = 0
    var rejected = 0
    var checked: Int { correct + wrong + missing + outside + rejected }
    var known: Int { correct + wrong + missing }
    var proposed: Int { correct + wrong + outside }
    var knownAccuracy: Double? { known > 0 ? Double(correct) / Double(known) : nil }

    init(_ clips: [VoiceReviewClip], decisions: [UUID: VoiceJudgment]) {
        for clip in clips {
            switch decisions[clip.id] {
            case .known(let actual):
                if let match = clip.prediction {
                    if match == actual { correct += 1 } else { wrong += 1 }
                } else { missing += 1 }
            case .other:
                if clip.prediction == nil { rejected += 1 } else { outside += 1 }
            case nil: continue
            }
        }
    }
}

enum VoiceReviewPlan {
    // Use the same automatic turns as the roster. Add disjoint clips spread
    // across the meeting without selecting for a successful prediction.
    static func clips(meeting: UUID, entries: [CanonicalTranscriptEntry], unsafe: Set<UUID>,
                      online: Bool, extended: Bool) -> [VoiceReviewClip] {
        let groups = VoiceGroup.make(entries, excluding: unsafe, preserveAll: extended)
        var result: [VoiceReviewClip] = []
        for group in groups.prefix(24) {
            let automatic = group.automatic
            func add(_ turn: TranscriptDisplayTurn, automatic: Bool) {
                var track = AudioTrack.master
                if online && turn.source == .microphone { track = .microphone }
                if online && turn.source == .system { track = .system }
                let source = VoiceSampleSource(meetingID: meeting, track: track, start: turn.startTime, end: turn.endTime)
                result.append(.init(id: turn.id, source: source, group: group.id, automatic: automatic))
            }
            for turn in automatic { add(turn, automatic: true) }
            guard extended else { continue }
            for turn in group.reviewWindows.dropFirst(automatic.count) { add(turn, automatic: false) }
        }
        return result
    }
}
