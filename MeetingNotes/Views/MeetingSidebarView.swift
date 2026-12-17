import SwiftUI

struct MeetingSidebarView: View {
    @Bindable var viewModel: MeetingLibraryViewModel
    @Bindable private var projects = MeetingProjects.shared
    @State private var pendingDeletion: RemovalSelection?
    @State private var renameRequest: RenameRequest?

    var body: some View {
        VStack(spacing: 4) {
            ProjectPicker(isSidebar: true).padding(.horizontal, 12).padding(.top, 8)
            .disabled(viewModel.isStarting || viewModel.isImporting)
            .onChange(of: projects.active) {
                if let selected = viewModel.selectedMeetingID, let active = projects.active,
                   projects.project(of: selected) != active { viewModel.returnHome() }
            }
            meetingList
        }
    }

    private var visibleMeetings: [MeetingRecord] {
        guard let active = projects.active else { return viewModel.meetings }
        return viewModel.meetings.filter { projects.project(of: $0.id) == active }
    }

    private var meetingList: some View {
        List(selection: $viewModel.selectedMeetingID) {
            ForEach(visibleMeetings, id: \.id) { meeting in
                MeetingSidebarRow(meeting: meeting)
                    .tag(meeting.id)
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            viewModel.togglePinned(id: meeting.id)
                        } label: {
                            Label(
                                meeting.isPinned ? "取消置顶" : "置顶会议",
                                systemImage: meeting.isPinned
                                    ? "pin.slash"
                                    : "pin.fill"
                            )
                        }
                        .tint(.orange)
                        .disabled(isPinning(meeting))
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDeletion = .init(id: meeting.id)
                        } label: {
                            Label("删除会议", systemImage: "trash")
                        }
                        .disabled(!canDelete(meeting))
                    }
                    .contextMenu {
                        Menu("移至项目") {
                            Button("未分组") { projects.assign(meeting.id, to: nil) }
                            ForEach(projects.projects) { project in
                                Button(project.name) { projects.assign(meeting.id, to: project.id) }
                            }
                        }.disabled(meeting.endedAt == nil)
                        Button("重命名") {
                            renameRequest = RenameRequest(meeting: meeting)
                        }
                        .disabled(!canRename(meeting))
                        .accessibilityIdentifier("meeting.context.rename")

                        Button(meeting.isPinned ? "取消置顶" : "置顶会议") {
                            viewModel.togglePinned(id: meeting.id)
                        }
                        .disabled(isPinning(meeting))
                        .accessibilityIdentifier("meeting.context.pin")

                        Divider()

                        Button("删除会议", role: .destructive) {
                            pendingDeletion = .init(id: meeting.id)
                        }
                        .disabled(!canDelete(meeting))
                        .accessibilityIdentifier("meeting.context.delete")
                    }
            }
        }
        .scrollContentBackground(.hidden)
        .background(.clear)
        .navigationTitle(projects.current?.name ?? "全部会议")
        .accessibilityIdentifier("meeting.sidebar")
        .sheet(item: $renameRequest) { request in
            MeetingRenameSheet(
                meetingID: request.id,
                originalTitle: request.title,
                viewModel: viewModel
            )
        }
        .sheet(item: $pendingDeletion) { request in
            if let meeting = viewModel.listedMeeting(id: request.id) {
                MeetingRemovalSheet(model: viewModel, meeting: meeting)
            }
        }
    }

    private func canDelete(_ meeting: MeetingRecord) -> Bool {
        viewModel.canDelete(meeting)
            && !viewModel.deletingMeetingIDs.contains(meeting.id)
    }

    private func canRename(_ meeting: MeetingRecord) -> Bool {
        viewModel.canRename(meeting)
            && !viewModel.renamingMeetingIDs.contains(meeting.id)
    }

    private func isPinning(_ meeting: MeetingRecord) -> Bool {
        viewModel.pinningMeetingIDs.contains(meeting.id)
    }
}

private struct RenameRequest: Identifiable {
    let id: UUID
    let title: String

    init(meeting: MeetingRecord) {
        id = meeting.id
        title = meeting.title
    }
}

private struct MeetingSidebarRow: View {
    let meeting: MeetingRecord

    var body: some View {
        let archiveDisplayState = MeetingNotionArchiveDisplayState.resolve(
            notionSyncStateRawValue: meeting.notionSyncStateRawValue,
            contentRevision: meeting.contentRevision,
            syncedContentRevision: meeting.notionSyncedContentRevision,
            summary: meeting.summary?.archiveState,
            detailedMinutes: meeting.detailedMinutes?.archiveState,
            legacyMeetingState: meeting.state,
            hasNotionPage: hasNotionPage
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if meeting.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                Text(meeting.title)
                    .font(.headline)
                    .lineLimit(1)
            }

            Text(meeting.startedAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Label(
                    meeting.mode == .offline ? "线下" : "在线",
                    systemImage: meeting.mode == .offline
                        ? "person.2.fill"
                        : "display"
                )
                Label(
                    MeetingDisplayFormat.duration(meeting.activeDuration),
                    systemImage: "clock"
                )
                Spacer(minLength: 0)
                Image(systemName: archiveDisplayState.symbolName)
                    .foregroundStyle(color(for: archiveDisplayState))
                    .accessibilityLabel(archiveDisplayState.accessibilityLabel)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(meeting.title)，\(meeting.isPinned ? "已置顶" : "未置顶")，\(meeting.mode == .offline ? "线下会议" : "在线会议")，\(MeetingDisplayFormat.duration(meeting.activeDuration))，\(archiveDisplayState.accessibilityLabel)"
        )
        .accessibilityValue(
            meeting.isPinned ? "已置顶" : "未置顶"
        )
        .accessibilityIdentifier("meeting.historyRow")
    }

    private var hasNotionPage: Bool {
        meeting.notionPageID?.isEmpty == false
            || meeting.notionPageURL?.isEmpty == false
    }

    private func color(
        for state: MeetingNotionArchiveDisplayState
    ) -> Color {
        switch state {
        case .none: .secondary
        case .dirty, .syncing: .blue
        case .failed: .orange
        case .complete: .green
        }
    }
}
