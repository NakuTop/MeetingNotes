import QuickLook
import SwiftUI

struct TranscriptDisplayEntry: Identifiable, Equatable {
    let id: UUID
    let correctionID: UUID?
    let transcriptIDs: [UUID]
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String
    let speakerID: String?
    let source: TranscriptAudioSource
    var attributionStatus: SpeakerAttributionStatus? = nil
    var sourceEvidence: SpeakerSourceEvidence? = nil
    var reviewHint: SpeakerReviewHint? = nil
}

struct TranscriptDisplayTurn: Identifiable, Equatable {
    let canonicalEntryID: UUID
    let correctionID: UUID?
    let transcriptIDs: [UUID]
    let startTime: TimeInterval
    let endTime: TimeInterval
    let text: String
    var speakerID: String?
    let source: TranscriptAudioSource
    let isHighlighted: Bool
    var attributionStatus: SpeakerAttributionStatus? = nil
    var sourceEvidence: SpeakerSourceEvidence? = nil
    var reviewHint: SpeakerReviewHint? = nil

    var id: UUID {
        transcriptIDs[0]
    }
}

struct TranscriptSpeakerBadge: Equatable, Sendable {
    let label: String
    let paletteIndex: Int
    let isLocalUser: Bool
}

enum TranscriptSpeakerDisplayPolicy {
    private static let paletteCount = 6

    static func badge(
        speakerID: String?,
        source: TranscriptAudioSource,
        customNames: [String: String] = [:],
        attributionStatus: SpeakerAttributionStatus? = nil
    ) -> TranscriptSpeakerBadge? {
        guard let label = TranscriptSpeakerLabelPolicy.label(
            speakerID: attributionStatus == .inferred ? speakerID : speakerID ?? AutomaticSpeakerAttribution.defaultID(for: source),
            source: source,
            customNames: customNames,
            attributionStatus: attributionStatus
        ) else { return nil }
        return TranscriptSpeakerBadge(
            label: label,
            paletteIndex: paletteIndex(speakerID: speakerID),
            isLocalUser: source == .microphone
        )
    }

    static func localizedHint(for turn: TranscriptDisplayTurn, match: PreparedVoice?) -> String? {
        guard turn.attributionStatus == .attributed, turn.sourceEvidence != .possibleEcho,
              let match, match.groupOnly, !match.automatic, !turn.transcriptIDs.isEmpty,
              turn.transcriptIDs.allSatisfy({ match.replay[$0] != nil }) else { return nil }
        return match.suggestion.name
    }

    static func applyingVoice(_ name: String?, to badge: TranscriptSpeakerBadge?,
                              status: SpeakerAttributionStatus?, evidence: SpeakerSourceEvidence?) -> TranscriptSpeakerBadge? {
        guard let badge, let name, status == .attributed, evidence != .possibleEcho else { return badge }
        return TranscriptSpeakerBadge(label: name + "（声纹）", paletteIndex: badge.paletteIndex, isLocalUser: badge.isLocalUser)
    }

    private static func paletteIndex(speakerID: String?) -> Int {
        guard let numberText = speakerID?.split(separator: "-").last,
              let number = Int(numberText),
              number > 0 else { return 0 }
        return (number - 1) % paletteCount
    }
}

@MainActor
enum TranscriptDisplayPolicy {
    static func entries(
        from transcripts: [TranscriptRecord]
    ) -> [TranscriptDisplayEntry] {
        entries(
            from: TranscriptCorrectionResolver.resolve(
                transcripts: transcripts,
                corrections: []
            )
        )
    }

    static func entries(
        from transcripts: [CanonicalTranscriptEntry]
    ) -> [TranscriptDisplayEntry] {
        ordered(transcripts).compactMap { displayEntry($0) }
    }

    private static func ordered(
        _ entries: [CanonicalTranscriptEntry]
    ) -> [CanonicalTranscriptEntry] {
        func precedes(_ a: CanonicalTranscriptEntry, _ b: CanonicalTranscriptEntry) -> Bool {
            a.startTime == b.startTime ? a.endTime < b.endTime : a.startTime < b.startTime
        }
        // Canonical projections normally arrive in order. Keep their shared
        // storage unless an edit or a tie in start times requires a reorder.
        for i in entries.indices.dropFirst() where precedes(entries[i], entries[i - 1]) {
            return entries.sorted { precedes($0, $1) }
        }
        return entries
    }

    private static func displayEntry(_ transcript: CanonicalTranscriptEntry) -> TranscriptDisplayEntry? {
        let text = TranscriptTextSanitizer.nonEmpty(transcript.text)
        // An emptied manual edit must retain its native editor and
        // undo target after autosave. Empty generated rows stay hidden.
        guard text != nil || transcript.isManuallyEdited else { return nil }
        return TranscriptDisplayEntry(
            id: transcript.id,
            correctionID: transcript.isManuallyEdited ? transcript.id : nil,
            transcriptIDs: transcript.transcriptIDs.isEmpty ? [transcript.id] : transcript.transcriptIDs,
            startTime: transcript.startTime,
            endTime: transcript.endTime,
            text: text ?? "",
            speakerID: transcript.speakerID,
            source: transcript.source,
            attributionStatus: transcript.attributionStatus,
            sourceEvidence: transcript.sourceEvidence,
            reviewHint: transcript.reviewHint
        )
    }

    static func turns(
        from transcripts: [TranscriptRecord],
        bookmarks: [BookmarkRecord]
    ) -> [TranscriptDisplayTurn] {
        turns(
            from: TranscriptCorrectionResolver.resolve(
                transcripts: transcripts,
                corrections: []
            ),
            bookmarks: bookmarks
        )
    }

    static func turns(
        from transcripts: [CanonicalTranscriptEntry],
        bookmarks: [BookmarkRecord],
        preservingDraftTargets: [MeetingTranscriptEditTarget] = [],
        uncertainGroupingBoundaries: [TimeInterval] = []
    ) -> [TranscriptDisplayTurn] {
        appending(
            transcripts,
            to: [],
            bookmarks: bookmarks,
            preservingDraftTargets: preservingDraftTargets,
            uncertainGroupingBoundaries: uncertainGroupingBoundaries
        )
    }

    /// The caller verifies that earlier entries and grouping inputs are
    /// unchanged, so only the existing last turn can absorb an appended entry.
    static func appending(
        _ transcripts: [CanonicalTranscriptEntry],
        to existingTurns: [TranscriptDisplayTurn],
        bookmarks: [BookmarkRecord],
        preservingDraftTargets: [MeetingTranscriptEditTarget] = [],
        uncertainGroupingBoundaries: [TimeInterval] = []
    ) -> [TranscriptDisplayTurn] {
        guard !transcripts.isEmpty else { return existingTurns }
        let appendedEntries = ordered(transcripts).lazy.compactMap { displayEntry($0) }
        // Read each SwiftData bookmark once. Equal radii put the ends of
        // these windows in the same order as the starts, even at time zero.
        let windows = bookmarks.map { BookmarkWindow(bookmarkTime: $0.timestamp) }
            .sorted { $0.bookmarkTime < $1.bookmarkTime }
        var nextWindow = 0
        let annotationBoundaries = uncertainGroupingBoundaries.filter(\.isFinite).sorted()
        var draftScopes: [UUID: Set<Int>] = [:]
        for (index, target) in preservingDraftTargets.enumerated() {
            for id in target.transcriptIDs { draftScopes[id, default: []].insert(index) }
        }
        var turns = existingTurns
        var current = turns.popLast().map {
            TurnAccumulator(
                turn: $0,
                draftMembership: draftMembership(
                    transcriptIDs: $0.transcriptIDs,
                    scopes: draftScopes
                )
            )
        }

        for entry in appendedEntries {
            while nextWindow < windows.count && windows[nextWindow].range.upperBound < entry.startTime {
                nextWindow += 1
            }
            let highlighted = nextWindow < windows.count && windows[nextWindow].intersects(
                transcriptStart: entry.startTime, transcriptEnd: entry.endTime
            )
            let membership = draftMembership(
                transcriptIDs: entry.transcriptIDs,
                scopes: draftScopes
            )
            if current?.canAppend(
                entry,
                highlighted: highlighted,
                draftMembership: membership,
                uncertainGroupingBoundaries: annotationBoundaries
            ) == true {
                current?.append(entry)
            } else {
                if let current {
                    turns.append(current.turn)
                }
                current = TurnAccumulator(
                    entry: entry,
                    highlighted: highlighted,
                    draftMembership: membership
                )
            }
        }

        if let current {
            turns.append(current.turn)
        }
        return turns
    }

    @MainActor
    private struct TurnAccumulator {
        let canonicalEntryID: UUID
        let correctionID: UUID?
        var transcriptIDs: [UUID]
        let startTime: TimeInterval
        var endTime: TimeInterval
        var text: String
        let speakerID: String?
        let source: TranscriptAudioSource
        let isHighlighted: Bool
        let draftMembership: Set<Int>
        var attributionStatus: SpeakerAttributionStatus?
        var sourceEvidence: SpeakerSourceEvidence?
        var reviewHint: SpeakerReviewHint?

        init(
            entry: TranscriptDisplayEntry,
            highlighted: Bool,
            draftMembership: Set<Int>
        ) {
            canonicalEntryID = entry.id
            correctionID = entry.correctionID
            transcriptIDs = entry.transcriptIDs
            startTime = entry.startTime
            endTime = entry.endTime
            text = entry.text
            speakerID = entry.speakerID
            source = entry.source
            isHighlighted = highlighted
            self.draftMembership = draftMembership
            attributionStatus = entry.attributionStatus
            sourceEvidence = entry.sourceEvidence
            reviewHint = entry.reviewHint
        }

        init(turn: TranscriptDisplayTurn, draftMembership: Set<Int>) {
            canonicalEntryID = turn.canonicalEntryID
            correctionID = turn.correctionID
            transcriptIDs = turn.transcriptIDs
            startTime = turn.startTime
            endTime = turn.endTime
            text = turn.text
            speakerID = turn.speakerID
            source = turn.source
            isHighlighted = turn.isHighlighted
            self.draftMembership = draftMembership
            attributionStatus = turn.attributionStatus
            sourceEvidence = turn.sourceEvidence
            reviewHint = turn.reviewHint
        }

        func canAppend(
            _ entry: TranscriptDisplayEntry,
            highlighted: Bool,
            draftMembership: Set<Int>,
            uncertainGroupingBoundaries: [TimeInterval]
        ) -> Bool {
            let sameKnownSpeaker = speakerID != nil && speakerID == entry.speakerID
            let sameUncertainCandidate = speakerID == nil && entry.speakerID == nil &&
                attributionStatus == .uncertain && entry.attributionStatus == .uncertain &&
                reviewHint.map { hint in entry.reviewHint.map { hint.canGroup(with: $0) } ?? false } == true
            guard sameKnownSpeaker || sameUncertainCandidate,
                  correctionID == nil,
                  entry.correctionID == nil else {
                return false
            }
            // An override and its "restore automatic" action belong only to
            // the rows the user selected, even if adjacent IDs now agree.
            if attributionStatus != entry.attributionStatus {
                let boundaries: [SpeakerAttributionStatus?] = [.manuallyAssigned, .uncertain, .inferred, .overlapping]
                if boundaries.contains(attributionStatus) || boundaries.contains(entry.attributionStatus) { return false }
            }
            if sameUncertainCandidate, entry.startTime < endTime - 0.02 { return false }
            var lower = 0, upper = uncertainGroupingBoundaries.count
            while lower < upper {
                let mid = (lower + upper) / 2
                if uncertainGroupingBoundaries[mid] <= startTime { lower = mid + 1 } else { upper = mid }
            }
            if lower < uncertainGroupingBoundaries.count,
               uncertainGroupingBoundaries[lower] <= entry.startTime { return false }
            return source == entry.source
                && (!sameUncertainCandidate || entry.startTime <= endTime + 0.15)
                && isHighlighted == highlighted
                && self.draftMembership == draftMembership
        }

        mutating func append(_ entry: TranscriptDisplayEntry) {
            transcriptIDs.append(contentsOf: entry.transcriptIDs)
            endTime = max(endTime, entry.endTime)
            text.append(" ")
            text.append(entry.text)
            if attributionStatus != entry.attributionStatus { attributionStatus = .inferred }
            if sourceEvidence != entry.sourceEvidence {
                sourceEvidence = sourceEvidence == .possibleEcho || entry.sourceEvidence == .possibleEcho ? .possibleEcho : .mixed
            }
            reviewHint = SpeakerReviewHint.consensus([reviewHint, entry.reviewHint])
        }

        var turn: TranscriptDisplayTurn {
            TranscriptDisplayTurn(
                canonicalEntryID: canonicalEntryID,
                correctionID: correctionID,
                transcriptIDs: transcriptIDs,
                startTime: startTime,
                endTime: endTime,
                text: text,
                speakerID: speakerID,
                source: source,
                isHighlighted: isHighlighted,
                attributionStatus: attributionStatus,
                sourceEvidence: sourceEvidence,
                reviewHint: reviewHint
            )
        }
    }

    private static func draftMembership(
        transcriptIDs: [UUID],
        scopes: [UUID: Set<Int>]
    ) -> Set<Int> {
        guard !scopes.isEmpty else { return [] }
        if transcriptIDs.count == 1 { return scopes[transcriptIDs[0]] ?? [] }
        var matches: Set<Int> = []
        for id in transcriptIDs {
            if let memberships = scopes[id] { matches.formUnion(memberships) }
        }
        return matches
    }
}

struct TranscriptView: View {
    let projection: MeetingTimelineProjectionSnapshot
    var customSpeakerNames: [String: String] = [:]
    var recognizedSpeakerNames: [String: String] = [:]
    var locatedVoices: [String: PreparedVoice] = [:]
    var frequentSpeakerNames: [String] = []
    var speakerNameErrorMessage: String?
    var onBeginSpeakerEditing: (() -> Void)?
    var onRenameSpeaker: ((String, String) -> Bool)?
    var onClearSpeakerName: ((String) -> Bool)?
    var onListen: ((Double, Double) -> Void)?
    var onRetryClip: ((MeetingTranscriptEditTarget) -> Void)?
    var onVoice: ((MeetingTranscriptEditTarget) -> Void)?
    var onAssignSpeaker: ((MeetingTranscriptEditTarget, String?, Bool) -> Bool)?
    var onChangeTranscript: ((String, MeetingTranscriptEditTarget) -> Void)?
    var onFlushEdits: (() -> Void)?
    var onRequestExactReplacement: ((String) -> Void)?
    var transcriptText: (MeetingTranscriptEditTarget) -> String = {
        $0.originalText
    }
    var noteText: (MeetingNoteDisplayItem) -> String = { $0.text }
    var onChangeNote: ((String, MeetingNoteDisplayItem) -> Void)?
    var onDeleteNote: ((MeetingNoteDisplayItem) -> Void)?
    var onResolveScreenshot:
        ((MeetingScreenshotDisplayItem) async -> URL?)?
    var onDeleteScreenshot: ((MeetingScreenshotDisplayItem) -> Void)?

    @State private var editingSpeaker: TranscriptSpeakerEditingTarget?
    @State private var previewURL: URL?

    private var timelineItems: [MeetingTimelineDisplayItem] {
        projection.timelineItems
    }

    private var speakerOptions: [TranscriptSpeakerOption] {
        guard !recognizedSpeakerNames.isEmpty else { return projection.speakerOptions }
        return projection.speakerOptions.map { option in
            guard customSpeakerNames[option.speakerID] == nil, let name = recognizedSpeakerNames[option.speakerID] else { return option }
            let badge = TranscriptSpeakerBadge(label: name + " · " + option.badge.label,
                                               paletteIndex: option.badge.paletteIndex, isLocalUser: option.badge.isLocalUser)
            return TranscriptSpeakerOption(speakerID: option.speakerID, badge: badge)
        }
    }

    var body: some View {
        Group {
            if timelineItems.isEmpty {
                Label("暂无转录、笔记或截图", systemImage: "text.bubble")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let options = speakerOptions
                LazyVStack(alignment: .leading, spacing: 8) {
                    if let speakerNameErrorMessage {
                        Label(speakerNameErrorMessage, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if !options.isEmpty {
                        speakerSelector(options)
                            .padding(.bottom, 4)
                    }

                    ForEach(timelineItems) { item in
                        TranscriptTimelineRow {
                            timelineRow(item, options: options)
                        }
                    }
                }
            }
        }
        .popover(item: $editingSpeaker, arrowEdge: .top) { target in
            SpeakerNameEditor(
                currentName: target.currentName,
                frequentNames: frequentSpeakerNames,
                canRestoreDefault: target.hasCustomName,
                errorMessage: speakerNameErrorMessage,
                onSave: { newName in
                    if onRenameSpeaker?(target.speakerID, newName) == true {
                        editingSpeaker = nil
                    }
                },
                onRestoreDefault: {
                    if onClearSpeakerName?(target.speakerID) == true {
                        editingSpeaker = nil
                    }
                },
                onCancel: {
                    editingSpeaker = nil
                }
            )
        }
        .quickLookPreview($previewURL)
    }

    @ViewBuilder
    private func timelineRow(
        _ item: MeetingTimelineDisplayItem,
        options: [TranscriptSpeakerOption]
    ) -> some View {
        switch item {
        case let .transcript(turn):
            transcriptRow(turn, options: options)
        case let .note(note):
            MeetingNoteTimelineEventView(
                item: note,
                text: Binding(
                    get: { noteText(note) },
                    set: { value in
                        onChangeNote?(value, note)
                    }
                ),
                onFlush: onFlushEdits,
                onRequestExactReplacement:
                    onRequestExactReplacement,
                onDelete: onDeleteNote.map { action in
                    { action(note) }
                }
            )
        case let .screenshot(screenshot):
            MeetingScreenshotTimelineEventView(
                item: screenshot,
                resolveURL: {
                    guard let onResolveScreenshot else {
                        return nil
                    }
                    return await onResolveScreenshot(screenshot)
                },
                onOpen: { previewURL = $0 },
                onDelete: onDeleteScreenshot.map { action in
                    { action(screenshot) }
                }
            )
        }
    }

    private func transcriptRow(
        _ turn: TranscriptDisplayTurn,
        options: [TranscriptSpeakerOption]
    ) -> some View {
        let baseBadge = TranscriptSpeakerDisplayPolicy.badge(
            speakerID: turn.speakerID,
            source: turn.source,
            customNames: customSpeakerNames,
            attributionStatus: turn.attributionStatus == .inferred &&
                (turn.reviewHint?.reason == .missingSpeech || turn.reviewHint?.reason == .invalidTiming)
                    ? .uncertain : turn.attributionStatus
        )
        let autoName = turn.speakerID.flatMap { customSpeakerNames[$0] == nil ? recognizedSpeakerNames[$0] : nil }
        let portion = turn.speakerID.flatMap { id -> (String, [Range<Double>])? in
            guard customSpeakerNames[id] == nil, autoName == nil, let match = locatedVoices[id],
                  turn.attributionStatus == .attributed, turn.sourceEvidence != .possibleEcho else { return nil }
            let ranges = Set(turn.transcriptIDs.compactMap { match.replay[$0] }).sorted { $0.lowerBound < $1.lowerBound }
            return ranges.isEmpty ? nil : (match.suggestion.name,ranges)
        }
        let hint = turn.speakerID.flatMap { id in
            customSpeakerNames[id] == nil ? TranscriptSpeakerDisplayPolicy.localizedHint(
                for:turn, match:locatedVoices[id]) : nil
        }
        let speakerBadge = TranscriptSpeakerDisplayPolicy.applyingVoice(autoName ?? hint.map { "疑似" + $0 }, to: baseBadge,
            status: turn.attributionStatus, evidence: turn.sourceEvidence)
        let editTarget = MeetingTranscriptEditTarget(turn: turn)
        let displayedText = transcriptText(editTarget)
        let timecode = MeetingDisplayFormat.timecode(turn.startTime)
        let milliseconds = Int((turn.startTime * 1_000).rounded())

        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button {
                onListen?(turn.startTime, turn.endTime)
            } label: {
                Label(timecode, systemImage: "play.circle")
                    .font(.caption.monospacedDigit())
            }.buttonStyle(.borderless).disabled(onListen == nil).help("回听本段原话")
            if onAssignSpeaker != nil {
                Menu {
                    if let onVoice {
                        Button("标注说话人…") { onVoice(editTarget) }
                        Divider()
                    }
                    if let portion, let onListen {
                        if portion.1.count == 1, let first = portion.1.first {
                            Button("回听疑似\(portion.0)的原句") { onListen(first.lowerBound, first.upperBound) }
                        } else {
                            Menu("回听疑似\(portion.0)的原句") {
                                ForEach(portion.1, id: \.self) { range in
                                    Button(MeetingDisplayFormat.timecode(range.lowerBound)) {
                                        onListen(range.lowerBound, range.upperBound)
                                    }
                                }
                            }
                        }
                        Divider()
                    }
                    Text("指定这段的说话人")
                    ForEach(options) { option in
                        Button(option.badge.label) {
                            _ = onAssignSpeaker?(editTarget, option.speakerID, false)
                        }
                    }
                    Button("新说话人") {
                        _ = onAssignSpeaker?(editTarget, nil, true)
                    }
                    if turn.attributionStatus == .manuallyAssigned {
                        Button("恢复自动标注") { _ = onAssignSpeaker?(editTarget, nil, false) }
                    }
                    if let speakerID = turn.speakerID, let speakerBadge = baseBadge,
                       turn.attributionStatus != .overlapping, turn.attributionStatus != .uncertain,
                       turn.attributionStatus != .inferred {
                        Divider()
                        Button("重命名此说话人…") {
                            beginEditing(speakerID: speakerID, badge: speakerBadge)
                        }
                    }
                    if let onRetryClip {
                        Divider()
                        Button("本段重新转写…") { onRetryClip(editTarget) }
                            .disabled(turn.endTime - turn.startTime > 120 || turn.endTime - turn.startTime < 0.15)
                    }
                } label: {
                    if let speakerBadge {
                        speakerBadgeView(speakerBadge)
                        if portion != nil && hint == nil {
                            Image(systemName:"waveform").accessibilityLabel("有可核对的原句")
                        }
                    }
                    else { Text("指定说话人").font(.caption) }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(turn.attributionStatus == .inferred || turn.attributionStatus == .uncertain || turn.attributionStatus == .overlapping
                    ? "请回听后指定本段说话人。未确认的姓名不会用于总结。"
                    : "点击指定当前这段的说话人；人工标注优先于自动分离。")
                .accessibilityIdentifier("meeting.transcripts.assignSpeaker.\(turn.id)")
            } else if let speakerBadge {
                Text(speakerBadge.label).font(.caption).foregroundStyle(.secondary)
            }
            if let evidence = turn.sourceEvidence {
                Image(systemName: evidence == .possibleEcho ? "waveform.badge.exclamationmark" : "waveform")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(evidence.explanation)
                    .accessibilityLabel(evidence.explanation)
            }
            InlineEditableMeetingText(
                text: Binding(
                    get: { transcriptText(editTarget) },
                    set: { value in
                        onChangeTranscript?(value, editTarget)
                    }
                ),
                accessibilityIdentifier:
                    "meeting.transcripts.text.\(milliseconds)",
                onFlush: {
                    onFlushEdits?()
                },
                onRequestExactReplacement: onRequestExactReplacement
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(9)
        .background(
            turn.isHighlighted
                ? Color.accentColor.opacity(0.14)
                : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            "meeting.transcripts.turn.\(milliseconds)"
        )
        .accessibilityLabel(
            "\(timecode)\(speakerBadge.map { "，\($0.label)" } ?? "")，\(displayedText)\(turn.isHighlighted ? "，书签附近" : "")"
        )
    }

    private func speakerSelector(_ options: [TranscriptSpeakerOption]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("说话人")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(options) { option in
                        speakerButton(
                            speakerID: option.speakerID,
                            badge: option.badge,
                            accessibilityIdentifier:
                                "meeting.transcripts.speaker.\(option.speakerID)"
                        )
                    }
                }
            }
        }
    }

    private func speakerButton(
        speakerID: String,
        badge: TranscriptSpeakerBadge,
        accessibilityIdentifier: String
    ) -> some View {
        Button {
            beginEditing(
                speakerID: speakerID,
                badge: badge
            )
        } label: {
            speakerBadgeView(badge)
        }
        .buttonStyle(.plain)
        .disabled(onRenameSpeaker == nil)
        .help("修改“\(badge.label)”的名称")
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func beginEditing(
        speakerID: String,
        badge: TranscriptSpeakerBadge
    ) {
        guard onRenameSpeaker != nil else { return }
        onBeginSpeakerEditing?()
        editingSpeaker = TranscriptSpeakerEditingTarget(
            speakerID: speakerID,
            currentName: customSpeakerNames[speakerID] ?? recognizedSpeakerNames[speakerID] ?? badge.label,
            hasCustomName: customSpeakerNames[speakerID] != nil
        )
    }

    private func speakerBadgeView(_ badge: TranscriptSpeakerBadge) -> some View {
        let color = badge.isLocalUser
            ? Color.accentColor
            : speakerPalette[badge.paletteIndex % speakerPalette.count]
        return Text(badge.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
    }

    private var speakerPalette: [Color] {
        [.purple, .teal, .indigo, .pink, .orange, .mint]
    }
}

/// One child per ForEach element. Resolve the row kind, draft and native
/// editor only when LazyVStack requests that row's content.
private struct TranscriptTimelineRow<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

private struct TranscriptSpeakerEditingTarget: Identifiable {
    let speakerID: String
    let currentName: String
    let hasCustomName: Bool

    var id: String { speakerID }
}
