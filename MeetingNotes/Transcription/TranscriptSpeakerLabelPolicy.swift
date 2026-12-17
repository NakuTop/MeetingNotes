import Foundation

enum TranscriptSpeakerLabelPolicy {
    static func label(
        speakerID: String?,
        source: TranscriptAudioSource,
        customNames: [String: String] = [:],
        attributionStatus: SpeakerAttributionStatus? = nil
    ) -> String? {
        if attributionStatus == .overlapping { return "多人同时发言" }
        if attributionStatus == .uncertain { return "待确认" }
        if attributionStatus == .inferred {
            guard let speakerID,
                  let candidate = label(speakerID: speakerID, source: source, customNames: customNames) else {
                return "待确认"
            }
            return candidate + "（推测）"
        }
        guard let speakerID else { return nil }
        if let customName = customNames[speakerID]?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ), !customName.isEmpty {
            return customName
        }

        if speakerID.hasPrefix("speaker-") {
            return numberedLabel(speakerID: speakerID, prefix: "speaker", labelPrefix: "说话人")
        }
        if speakerID.hasPrefix("room-"), source == .mixed {
            return numberedLabel(speakerID: speakerID, prefix: "room", labelPrefix: "说话人")
        }
        switch (speakerID, source) {
        case ("me", .microphone):
            return "我"
        case ("remote", .system):
            return "远端"
        case (_, .system):
            return numberedLabel(
                speakerID: speakerID,
                prefix: "remote",
                labelPrefix: "远端"
            )
        case (_, .room):
            return numberedLabel(
                speakerID: speakerID,
                prefix: "room",
                labelPrefix: "说话人"
            )
        case (_, .mixed):
            return numberedLabel(
                speakerID: speakerID,
                prefix: "speaker",
                labelPrefix: "说话人"
            )
        case (_, .microphone):
            return nil
        }
    }

    private static func numberedLabel(
        speakerID: String,
        prefix: String,
        labelPrefix: String
    ) -> String? {
        let expectedPrefix = "\(prefix)-"
        guard speakerID.hasPrefix(expectedPrefix),
              let number = Int(speakerID.dropFirst(expectedPrefix.count)),
              number > 0 else {
            return nil
        }
        return "\(labelPrefix) \(number)"
    }
}
