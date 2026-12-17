import SwiftUI

struct QuoteRequest: Identifiable {
    var id = UUID()
    let text: String
    let meeting: MeetingRecord
}

struct MeetingQuoteView: View {
    let request: QuoteRequest
    @Bindable var player: MeetingAudioPlayerController
    @Bindable private var store = MeetingProjects.shared
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var index: QuoteIndex?
    @State private var candidates: [MeetingTranscriptInput] = []
    @State private var searching = true
    @State private var message = ""
    private var key: String? { store.link(meeting: request.meeting.id, text: request.text) }
    private var linked: MeetingTranscriptInput? { key.flatMap { index?.rows[$0] } }
    private struct Query: Equatable {
        let search: String
        let key: String?
        let ready: Bool
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("核对原话").font(.title2.bold())
                Spacer()
                Button("停止回听") { player.stopExcerpt() }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(request.text).lineLimit(3).textSelection(.enabled)
            if let linked {
                Text("已关联的转录").font(.headline)
                row(linked, pinned: true)
            } else if index != nil && key != nil { Text("原来源已发生变化，请重新核对。").foregroundStyle(.orange) }
            TextField("用关键词查找其他候选原话", text: $search).textFieldStyle(.roundedBorder)
            Text("候选按文字相似度排列，请听录音后再关联。").font(.callout).foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    let records = candidates
                    if searching { ProgressView().controlSize(.small) }
                    else if records.isEmpty { Text("没有匹配片段，请尝试其他关键词。") }
                    ForEach(records, id: \.sourceKey) { row($0, pinned: false) }
                }
            }
        }.padding(22).frame(width: 640,height: 530)
        .task {
            await Task.yield()
            let rows = MeetingDocumentInputBuilder.speech(for: request.meeting)
            let snapshot = await QuoteIndex.build(rows)
            if !Task.isCancelled { index = snapshot }
        }
        .task(id: Query(search: search, key: key, ready: index != nil)) {
            guard let index else { return }
            searching = true
            candidates = []
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled else { return }
            let hits = await index.find(search.isEmpty ? request.text : search, excluding: key)
            guard !Task.isCancelled else { return }
            candidates = hits
            searching = false
        }
        .onDisappear { player.stopExcerpt() }
    }
    private func row(_ item: MeetingTranscriptInput, pinned: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(MeetingDisplayFormat.timecode(item.startTime), systemImage: "play.circle") {
                    guard player.meetingID == request.meeting.id,
                          player.playExcerpt(start: item.startTime, end: item.endTime) else {
                        message = "录音未就绪或不可用。"; return
                    }
                    message = ""
                }
                if let label = item.speakerLabel { Text(label).foregroundStyle(.secondary) }
                Spacer()
                Button(pinned ? "取消关联" : "关联此段") {
                    store.link(meeting: request.meeting.id, text: request.text, source: pinned ? nil : item.sourceKey)
                    message = store.error ?? ""
                }
            }.buttonStyle(.borderless)
            Text(item.text).textSelection(.enabled).lineLimit(pinned ? 4 : nil)
            Divider()
        }
    }
}

struct QuoteIndex: Sendable {
    let rows: [String: MeetingTranscriptInput]
    let sources: [ProjectSource]

    static func build(_ input: [MeetingTranscriptInput]) async -> QuoteIndex {
        var rows: [String: MeetingTranscriptInput] = [:]
        var sources: [ProjectSource] = []
        for row in input {
            if Task.isCancelled { break }
            let key = row.sourceKey
            guard rows.updateValue(row, forKey: key) == nil else { continue }
            sources.append(.init(kind: .speech, title: key, text: row.text,
                                 start: row.startTime, end: row.endTime, speaker: row.speakerLabel))
        }
        return .init(rows: rows, sources: sources)
    }

    func find(_ query: String, excluding key: String?) async -> [MeetingTranscriptInput] {
        let remaining = key.map { value in sources.filter { $0.title != value } } ?? sources
        return ProjectSearch.ranked(remaining, query: query, limit: 12).compactMap { rows[$0.title] }
    }
}
