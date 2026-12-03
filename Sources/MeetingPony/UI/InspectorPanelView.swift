import SwiftUI

struct InspectorPanelView: View {
    @ObservedObject var controller: MeetingController
    let meeting: MeetingRecord

    @State private var newActionTitle: String = ""
    @State private var newActionAssignee: String = ""
    @State private var newActionDue: String = ""
    @State private var showAddActionForm = false

    var body: some View {
        VStack(spacing: 0) {
            // Inspector Tab Picker
            Picker("", selection: $controller.inspectorTab) {
                ForEach(InspectorTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            switch controller.inspectorTab {
            case .summary:
                summaryContent
            case .speakers:
                speakersContent
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Summary & Action Items Tab

    private var summaryContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if controller.phase == .summarizing {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text(controller.isAppleIntelligenceAvailable
                             ? "Apple Intelligence is summarizing the call & extracting action items…"
                             : "Generating meeting summary & action items…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                } else if let summary = meeting.summary {
                    // Engine header & refresh
                    HStack {
                        Label(summary.engineName, systemImage: "sparkles")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.12))
                            .clipShape(Capsule())

                        Spacer()

                        Button {
                            controller.regenerateSummary(for: meeting.id)
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(controller.phase.isBusy)
                    }

                    // Executive Summary Card
                    InspectorSectionCard(title: "Executive Summary", icon: "text.alignleft") {
                        Text(summary.overview)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .lineSpacing(3)
                    }

                    // Action Items Card
                    InspectorSectionCard(
                        title: "Action Items (\(summary.actionItems.filter { !$0.isCompleted }.count) open)",
                        icon: "checklist"
                    ) {
                        if summary.actionItems.isEmpty {
                            Text("No action items were detected.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(summary.actionItems) { item in
                                    ActionItemRow(
                                        item: item,
                                        speakerColor: matchingSpeakerColor(for: item.assignee),
                                        onToggle: {
                                            controller.toggleActionItem(meetingID: meeting.id, itemID: item.id)
                                        },
                                        onDelete: {
                                            controller.deleteActionItem(meetingID: meeting.id, itemID: item.id)
                                        }
                                    )
                                }
                            }
                        }

                        Divider().padding(.vertical, 4)

                        if showAddActionForm {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Action item description…", text: $newActionTitle)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption)
                                HStack(spacing: 6) {
                                    TextField("Owner", text: $newActionAssignee)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption)
                                    TextField("Due (optional)", text: $newActionDue)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.caption)
                                }
                                HStack {
                                    Button("Cancel") {
                                        showAddActionForm = false
                                    }
                                    .controlSize(.mini)
                                    Spacer()
                                    Button("Add Item") {
                                        controller.addActionItem(
                                            meetingID: meeting.id,
                                            title: newActionTitle,
                                            assignee: newActionAssignee,
                                            dueDate: newActionDue
                                        )
                                        newActionTitle = ""
                                        newActionAssignee = ""
                                        newActionDue = ""
                                        showAddActionForm = false
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                    .disabled(newActionTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                                }
                            }
                        } else {
                            Button {
                                showAddActionForm = true
                            } label: {
                                Label("Add Action Item", systemImage: "plus.circle")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                        }
                    }

                    // Key Decisions
                    if !summary.keyDecisions.isEmpty {
                        InspectorSectionCard(title: "Key Decisions", icon: "checkmark.seal.fill") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(summary.keyDecisions, id: \.self) { decision in
                                    HStack(alignment: .top, spacing: 7) {
                                        Image(systemName: "arrow.right.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                            .padding(.top, 3)
                                        Text(decision)
                                            .font(.callout)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }

                    // Key Topics
                    if !summary.keyTopics.isEmpty {
                        InspectorSectionCard(title: "Topics Discussed", icon: "tag.fill") {
                            FlowTopicTags(tags: summary.keyTopics)
                        }
                    }

                    // Open Questions
                    if !summary.openQuestions.isEmpty {
                        InspectorSectionCard(title: "Open Questions & Risks", icon: "questionmark.circle.fill") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(summary.openQuestions, id: \.self) { q in
                                    HStack(alignment: .top, spacing: 7) {
                                        Text("•")
                                            .foregroundStyle(.orange)
                                        Text(q)
                                            .font(.callout)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text(controller.phase.isRecording
                             ? "Summary will be generated automatically when the meeting ends."
                             : "No summary yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)

                        if !meeting.segments.isEmpty && !controller.phase.isBusy {
                            Button {
                                controller.regenerateSummary(for: meeting.id)
                            } label: {
                                Label("Generate Summary & Action Items", systemImage: "sparkles")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }
            }
            .padding(14)
        }
    }

    // MARK: - Speakers Tab

    private var speakersContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if meeting.speakers.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.wave.2")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text("Recognized speakers will appear here automatically as people talk.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                } else {
                    let totalTime = max(1.0, meeting.speakers.reduce(0) { $0 + $1.totalSpeakingSeconds })

                    InspectorSectionCard(title: "Speaking Distribution", icon: "chart.bar.xaxis") {
                        GeometryReader { geo in
                            HStack(spacing: 2) {
                                ForEach(meeting.speakers) { sp in
                                    let frac = max(0.04, sp.totalSpeakingSeconds / totalTime)
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(sp.color)
                                        .frame(width: max(8, geo.size.width * frac - 2))
                                }
                            }
                        }
                        .frame(height: 10)
                    }

                    Text("Click any speaker's name to rename them across the transcript and action items:")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(meeting.speakers) { sp in
                        SpeakerEditableCard(
                            speaker: sp,
                            percentage: Int((sp.totalSpeakingSeconds / totalTime * 100).rounded()),
                            onRename: { newName in
                                controller.renameSpeaker(meetingID: meeting.id, speakerID: sp.id, newLabel: newName)
                            }
                        )
                    }
                }
            }
            .padding(14)
        }
    }

    private func matchingSpeakerColor(for assignee: String) -> Color {
        if let match = meeting.speakers.first(where: {
            $0.label.caseInsensitiveCompare(assignee) == .orderedSame
        }) {
            return match.color
        }
        return .accentColor
    }
}

// MARK: - Supporting Views

private struct InspectorSectionCard<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.secondary.opacity(0.15), lineWidth: 1)
        )
    }
}

private struct ActionItemRow: View {
    let item: ActionItem
    let speakerColor: Color
    let onToggle: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onToggle) {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(item.isCompleted ? .green : .secondary)
            }
            .buttonStyle(.plain)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.callout)
                    .strikethrough(item.isCompleted)
                    .foregroundStyle(item.isCompleted ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    Text(item.assignee)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(speakerColor.opacity(0.16))
                        .foregroundStyle(speakerColor)
                        .clipShape(Capsule())

                    if let due = item.dueDate, !due.isEmpty {
                        Label(due, systemImage: "calendar")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Text(item.priority.rawValue)
                        .font(.system(size: 9, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(item.priority.color.opacity(0.15))
                        .foregroundStyle(item.priority.color)
                        .clipShape(Capsule())
                }
            }

            Spacer(minLength: 4)

            if isHovering {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .onHover { isHovering = $0 }
    }
}

private struct SpeakerEditableCard: View {
    let speaker: SpeakerProfile
    let percentage: Int
    let onRename: (String) -> Void

    @State private var nameText: String = ""

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(speaker.color.opacity(0.18))
                    .frame(width: 34, height: 34)
                Text(speaker.initials)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(speaker.color)
            }

            VStack(alignment: .leading, spacing: 3) {
                TextField("Speaker name", text: $nameText, onCommit: {
                    onRename(nameText)
                })
                .textFieldStyle(.plain)
                .font(.callout.weight(.semibold))

                HStack(spacing: 8) {
                    Text("\(speaker.segmentCount) turns")
                    Text("•")
                    Text("\(Int(speaker.totalSpeakingSeconds.rounded()))s (\(percentage)%)")
                    if speaker.isLocalUser {
                        Text("• Local Mic")
                            .foregroundStyle(.indigo)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if nameText != speaker.label && !nameText.trimmingCharacters(in: .whitespaces).isEmpty {
                Button("Save") {
                    onRename(nameText)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(speaker.color.opacity(0.25), lineWidth: 1)
        )
        .onAppear { nameText = speaker.label }
        .onChange(of: speaker.label) { _, newVal in nameText = newVal }
    }
}

private struct FlowTopicTags: View {
    let tags: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(tags, id: \.self) { tag in
                HStack(spacing: 6) {
                    Image(systemName: "number")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(tag)
                        .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.12))
                .clipShape(Capsule())
            }
        }
    }
}
