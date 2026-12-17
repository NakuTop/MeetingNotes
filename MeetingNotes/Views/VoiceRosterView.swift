import SwiftUI

struct VoiceRosterView: View {
    let detail: MeetingDetailViewModel
    let player: MeetingAudioPlayerController
    let refresh: UUID
    let enroll: (VoiceGroup, TranscriptDisplayTurn, String?) -> Void
    let review: () -> Void
    let ask: () -> Void
    let manage: () -> Void
    let changed: () -> Void

    @State private var groups: [VoiceGroup] = []
    @State private var expanded = false
    @State private var notice = ""
    @State private var draft: VoiceRosterDraft?

    private struct Key: Equatable {
        let meeting: UUID
        let version: Int
        let enabled: Bool
        let refresh: UUID
    }

    var body: some View {
        let key = Key(meeting: detail.meetingID, version: detail.canonicalProjectionBuildCount,
                      enabled: detail.voiceEnabled, refresh: refresh)
        let names = detail.speakerDisplayNames
        let rows = MeetingVoiceRow.make(groups: groups, names: names, matches: detail.preparedVoices,
                                        skipped: detail.skippedVoices)
        let known = groups.filter { names[$0.id] != nil }
        let matches = rows.filter(\.automatic).count
        VStack(alignment: .leading, spacing: 6) {
            if !groups.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    ForEach(rows) { item in
                        Divider()
                        row(item.groups[0], names: names, combined: item.groups.count)
                    }
                    ForEach(known) { group in
                        Divider()
                        row(group, names: names)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("本场说话人 · \(known.count + rows.count)").font(.headline)
                        if matches > 0 {
                            Text("识别出 \(matches) 人").foregroundStyle(.secondary).font(.callout)
                        }
                        if detail.preparingVoices {
                            ProgressView().controlSize(.small).help(detail.preparedRevision == nil ? "正在本机比对声纹" : "正在核对整场录音")
                        }
                        Spacer()
                        if !rows.isEmpty {
                            Button(matches == rows.count ? "确认姓名" : "一次标注") { openRoster() }
                                .disabled(detail.isRetryingSpeakerDiarization)
                                .accessibilityIdentifier("voice.ask")
                        }
                        Menu {
                            if !detail.skippedVoices.isEmpty {
                                Button("恢复已跳过的 \(detail.skippedVoices.count) 组") { detail.restoreSkippedVoices() }
                            }
                            if key.enabled {
                                Button("重新识别") { detail.prepareMeetingVoices(force: true) }
                                    .disabled(detail.preparingVoices)
                                Button("核对与补样", action: ask)
                                Button("扩展识别", action: review).disabled(detail.preparingVoices)
                            }
                            Button("声纹库", action: manage)
                        } label: {
                            Label("说话人选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }
                }
                if !notice.isEmpty { Text(notice).font(.callout).foregroundStyle(.secondary) }
                else if let issue = detail.voiceNotice { Text(issue).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .task(id: key) {
            notice = ""
            // Do not queue disk and model work for meetings briefly passed
            // while navigating. Completion-triggered preparation is immediate.
            if groups.isEmpty && !detail.preparingVoices && detail.preparedRevision == nil {
                try? await Task.sleep(for: .milliseconds(180))
            }
            guard !Task.isCancelled else { return }
            groups = detail.voiceGroups()
            detail.prepareMeetingVoices()
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingVoiceLibraryChanged)) { _ in
            detail.prepareMeetingVoices(force: true)
        }
        .sheet(item: $draft, onDismiss: { player.stopExcerpt() }) { snapshot in
            VoiceRosterEditor(snapshot: snapshot, detail: detail, player: player, changed: changed)
        }
    }

    private func openRoster() {
        Task {
            await detail.flushEdits()
            guard !detail.hasPendingEdits, let meeting = detail.meeting else {
                notice = "请先保存转录修改。"
                return
            }
            player.stopExcerpt()
            draft = VoiceRosterDraft(groups: detail.voiceGroups(), names: meeting.speakerDisplayNames,
                matches: detail.preparedVoices, skipped: detail.skippedVoices, revision: meeting.contentRevision,
                libraryRevision: detail.preparedRevision, options: detail.voiceProfileNames + detail.frequentSpeakerNames,
                rosterVersion: detail.rosterVersion)
        }
    }

    private func row(_ group: VoiceGroup, names: [String:String], combined: Int = 1) -> some View {
        let match = detail.preparedVoices[group.id]
        let name = names[group.id] ?? (match?.automatic == true ? match?.suggestion.name : nil) ?? group.number
        let sample = match?.clip ?? group.windows.first ?? group.shortWindows.first ?? group.first
        return HStack {
            Button(MeetingDisplayFormat.timecode(sample.startTime), systemImage: "play.circle") {
                if player.meetingID != detail.meetingID || !player.playExcerpt(start: sample.startTime, end: min(sample.endTime, sample.startTime + 20)) {
                    notice = "录音尚未就绪，请稍后再试听。"
                } else { notice = "" }
            }.buttonStyle(.borderless).monospacedDigit().accessibilityLabel("回听\(name)")
            Text(name).fontWeight(.medium).lineLimit(1)
            if let match, !match.linkedSamples.isEmpty {
                Text("相似片段待核对").foregroundStyle(.secondary)
            } else if let match, let candidate = match.visibleName {
                Text(match.automatic ? "声纹识别" : "可能是 \(candidate)").foregroundStyle(.secondary)
            } else if let prior = group.priorLabel {
                Text("部分已标为 \(prior)").foregroundStyle(.secondary)
            }
            Spacer()
            Button(names[group.id] == nil ? "标注" : "编辑") {
                if combined > 1 || (names[group.id] == nil && sample.endTime - sample.startTime < 5) { openRoster() }
                else {
                    var target = group
                    if !target.windows.contains(sample) { target.windows.append(sample) }
                    enroll(target, sample, names[group.id] ?? group.priorLabel ?? match?.visibleName)
                }
            }.disabled(detail.isDocumentOperationInProgress || detail.isRetryingSpeakerDiarization)
        }.controlSize(.small)
    }
}

private extension VoiceGroup {
    var number: String {
        TranscriptSpeakerLabelPolicy.label(speakerID: id, source: source) ?? id
    }
}

extension VoiceRosterDraft {
    // A field belongs to every member of the row the user saw when editing.
    // Keep those IDs out of new buckets, even if an automatic name coincides.
    func refreshedRows(previous: [MeetingVoiceRow], keeping: Set<String>, split: Set<String>) -> [MeetingVoiceRow] {
        let fixed = previous.enumerated().filter { keeping.contains($0.element.id) }
        guard !fixed.isEmpty else { return rows(split: split) }
        let reserved = Set(fixed.flatMap { $0.element.groups.map(\.id) })
        var updated = MeetingVoiceRow.make(groups: groups.filter { !reserved.contains($0.id) },
            names: names, matches: matches, skipped: skipped, split: split)
        for (index,row) in fixed {
            // Do not restore a withdrawn or stale automatic name.
            let retain = row.automatic && row.groups.allSatisfy {
                guard let next = matches[$0.id], next.automatic else { return false }
                return next.suggestion.revision == row.match?.suggestion.revision &&
                    next.suggestion.profileID == row.match?.suggestion.profileID && next.visibleName == row.suggestedName
            }
            updated.insert(MeetingVoiceRow(groups: row.groups, match: retain ? matches[row.id] : nil),
                           at: min(index, updated.count))
        }
        return updated
    }

    // Save exactly the displayed memberships. Re-running automatic bucketing
    // here would silently apply a pending edit to newly recognized speakers.
    func displayedChanges(_ rows: [MeetingVoiceRow], edits: [String:String], ignored: Set<String>)
        -> (names: [String:String], skip: Set<String>) {
        var values = [String:String]()
        var skippedIDs = Set<String>()
        for row in rows {
            let value = edits[row.id] ?? (row.automatic ? row.suggestedName : nil) ?? ""
            for group in row.groups {
                values[group.id] = value
                if ignored.contains(row.id) { skippedIDs.insert(group.id) }
            }
        }
        return changes(split: Set(groups.map(\.id)), edits: values, ignored: skippedIDs)
    }
}

private struct VoiceRosterEditor: View {
    @State var snapshot: VoiceRosterDraft
    let detail: MeetingDetailViewModel
    let player: MeetingAudioPlayerController
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var edits: [String:String] = [:]
    @State private var ignored: Set<String> = []
    @State private var split: Set<String> = []
    @State private var samples: [String:Int] = [:]
    @State private var issue = ""
    @State private var saving = false
    @State private var displayed: [MeetingVoiceRow]?
    @State private var resultsID: UUID?
    @FocusState private var focusedID: String?

    var body: some View {
        let rows = displayed ?? snapshot.rows(split: split)
        let changes = snapshot.displayedChanges(rows, edits: edits, ignored: ignored)
        let auto = rows.contains { $0.automatic && edits[$0.id] == nil && !ignored.contains($0.id) }
        let waiting = auto && (detail.preparingVoices || resultsID != detail.voiceResultsID)
        let people = AppSettingsStore.normalizedSpeakerNames(snapshot.options + snapshot.names.values.sorted() + edits.values.sorted())
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("标注本场说话人").font(.title2.bold())
                Spacer()
                if detail.preparingVoices {
                    ProgressView().controlSize(.small)
                    Text(detail.preparedRevision == nil ? "正在识别，可先标注" : "正在核对整场录音").foregroundStyle(.secondary)
                } else { Text("\(rows.count) 人").foregroundStyle(.secondary) }
            }
            Text("留空可稍后标注，跳过的声音本场不再询问。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        entry(row, options: people)
                        Divider()
                    }
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange).font(.callout) }
            HStack {
                if detail.isDocumentOperationInProgress { Text("文档生成或同步完成后可保存").foregroundStyle(.secondary) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("保存本场标注") { save(changes, expectedResults: auto ? resultsID : nil) }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || waiting || snapshot.rosterVersion != detail.rosterVersion ||
                        detail.isDocumentOperationInProgress || (changes.names.isEmpty && changes.skip.isEmpty))
                    .help(waiting ? "整场核对完成后可保存自动填入的姓名" : "保存已填姓名和跳过的说话人")
                    .accessibilityIdentifier("voice.roster.save")
            }
        }
        .padding(22)
        .frame(width: 660, height: min(620, 230 + CGFloat(rows.count) * 88))
        .interactiveDismissDisabled(saving)
        .onChange(of: detail.voiceResultsID, initial: true) { _, _ in refreshRows() }
        .onChange(of: saving) { _, active in
            if !active && resultsID != detail.voiceResultsID { refreshRows() }
        }
    }

    private func refreshRows() {
        guard !saving, snapshot.rosterVersion == detail.rosterVersion else { return }
        var locked = Set(edits.keys).union(ignored)
        if let focusedID { locked.insert(focusedID) }
        let next = VoiceRosterDraft(groups: snapshot.groups, names: snapshot.names,
            matches: detail.preparedVoices, skipped: snapshot.skipped, revision: snapshot.revision,
            libraryRevision: detail.preparedRevision, options: detail.voiceProfileNames + detail.frequentSpeakerNames,
            rosterVersion: snapshot.rosterVersion)
        displayed = next.refreshedRows(previous: displayed ?? snapshot.rows(split: split), keeping: locked, split: split)
        snapshot = next
        resultsID = detail.voiceResultsID
    }

    private func entry(_ row: MeetingVoiceRow, options: [String]) -> some View {
        let id = row.id
        let clips = row.clips
        let index = min(samples[id] ?? 0, clips.count - 1)
        let sample = clips[index]
        let speaker = row.groups.first { $0.id == sample.speakerID } ?? row.groups[0]
        let muted = ignored.contains(id)
        let field = Binding<String>(get: { edits[id] ?? (row.automatic ? row.suggestedName : nil) ?? "" },
                                    set: { edits[id] = $0 })
        return HStack(spacing: 12) {
            Button { play(sample) } label: {
                Image(systemName: "play.circle.fill").font(.title)
            }.buttonStyle(.borderless).accessibilityLabel("回听\(speaker.number)")
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(speaker.number).fontWeight(.medium).lineLimit(1)
                    if row.groups.count > 1 {
                        Button("拆开 \(row.groups.count) 组") {
                            split.formUnion(row.groups.map(\.id))
                            if var current = displayed, let i = current.firstIndex(where: { $0.id == id }) {
                                current.replaceSubrange(i...i, with: row.groups.map {
                                    MeetingVoiceRow(groups: [$0], match: snapshot.matches[$0.id])
                                })
                                displayed = current
                            }
                            samples[id] = nil
                        }.disabled(muted)
                    }
                    if clips.count > 1 {
                        Button("换一段") {
                            let next = (index + 1) % clips.count
                            samples[id] = next
                            play(clips[next])
                        }
                    }
                    Text(MeetingDisplayFormat.timecode(sample.startTime)).monospacedDigit().foregroundStyle(.secondary)
                }.buttonStyle(.link).font(.callout)
                if let match = row.match, !match.linkedSamples.isEmpty {
                    if match.conflictingSamples.contains(sample.id) {
                        Text("声音有差异，可拆开标注").foregroundStyle(.orange).font(.callout)
                    } else if match.linkedSamples.contains(sample.id) {
                        Text("这段像\(match.suggestion.name) · 填名将标注\(row.groups.count) 组")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("其他发言 · 请回听核对").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text(sample.text).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    TextField("输入姓名", text: field).textFieldStyle(.roundedBorder)
                        .focused($focusedID, equals: id)
                        .accessibilityLabel("\(speaker.number)的姓名")
                    Menu {
                        ForEach(options, id: \.self) { name in Button(name) { field.wrappedValue = name } }
                    } label: { Label("选择姓名", systemImage: "person.crop.circle") }
                        .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize().disabled(options.isEmpty)
                }
                if row.automatic && field.wrappedValue == row.suggestedName {
                    Label("声纹识别", systemImage: "waveform").font(.caption).foregroundStyle(.secondary)
                } else if let name = row.suggestedName, field.wrappedValue.isEmpty {
                    Button("填入 \(name)") { field.wrappedValue = name }.font(.callout).buttonStyle(.link)
                }
            }.frame(width: 200).disabled(muted)
            Button(muted ? "撤销跳过" : "跳过") {
                if muted { ignored.remove(id) } else { ignored.insert(id) }
            }.frame(width: 78).buttonStyle(.link)
        }.padding(.vertical, 13).opacity(muted ? 0.6 : 1).disabled(saving)
    }

    private func play(_ clip: TranscriptDisplayTurn) {
        guard player.meetingID == detail.meetingID,
              player.playExcerpt(start: clip.startTime, end: min(clip.startTime + 20, clip.endTime)) else {
            issue = "录音尚未就绪，请稍后再试听。"
            return
        }
        issue = ""
    }

    private func save(_ changes: (names: [String:String], skip: Set<String>), expectedResults: UUID?) {
        guard !saving else { return }
        guard changes.names.values.allSatisfy({ $0.count <= 40 }) else { issue = "姓名最多 40 个字符。"; return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await detail.saveVoiceRoster(names: changes.names, skipped: changes.skip, revision: snapshot.revision,
                                                 libraryRevision: snapshot.libraryRevision, expectedRoster: snapshot.rosterVersion,
                                                 expectedResults: expectedResults)
                changed()
                dismiss()
            } catch VoiceprintError.staleOperation {
                issue = "会议或声纹已更新，请重新打开清单核对。"
            } catch { issue = "未能保存本次标注，请检查姓名后重试。" }
        }
    }
}
