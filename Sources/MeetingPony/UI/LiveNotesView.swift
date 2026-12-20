import SwiftUI

struct LiveNotesView: View {
    let controller: MeetingController
    let meeting: MeetingRecord
    let isLive: Bool
    let onJump: (UUID) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let pending = meeting.segments.filter(\.needsReview)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 15) {
                if let notes = meeting.liveNotes, let topic = notes.currentTopic {
                    let sources = Dictionary(meeting.segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                    let previous = notes.topics.dropLast().reversed()
                    let history = notes.items.filter { !$0.active }
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            heading(isLive ? "Current topic" : "Latest topic")
                            Spacer()
                            if let id = notes.lastID, let source = sources[id] {
                                Button { onJump(id) } label: {
                                    Text("THROUGH \(source.formattedEndTime)")
                                        .font(AppTheme.monoLabel(9, weight: .medium))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(AppTheme.inkSecondary(scheme))
                                .help("Last finalized sentence included in these notes")
                            }
                        }
                        Button { onJump(topic.titleSource) } label: {
                            Text(topic.title)
                                .font(.system(size: 16, weight: .semibold))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(.plain)
                        .help("Go to the source of this topic")
                        ForEach(notes.highlights(limit: 3, topic: topic.id)) { note in
                            item(note, sources: sources)
                        }
                    }
                    if !pending.isEmpty { reviewQueue(pending) }
                    section("Decisions", items: notes.active(.decision), sources: sources)
                    section("Action items", items: notes.active(.action), sources: sources)
                    section("Open questions", items: notes.active(.question), sources: sources)
                    if !previous.isEmpty {
                        DisclosureGroup {
                            ForEach(previous) { topic in
                                VStack(alignment: .leading, spacing: 6) {
                                    Button(topic.title) { onJump(topic.titleSource) }
                                        .buttonStyle(.plain)
                                        .font(.headline)
                                        .multilineTextAlignment(.leading)
                                    ForEach(notes.highlights(limit: 3, topic: topic.id)) { note in
                                        item(note, sources: sources)
                                    }
                                }
                                .padding(.top, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } label: { heading("Earlier topics · \(previous.count)") }
                    }
                    if !history.isEmpty {
                        DisclosureGroup {
                            ForEach(history.reversed()) { note in
                                item(note, sources: sources).padding(.top, 6)
                            }
                        } label: { heading("History · \(history.count)") }
                    }
                } else if !pending.isEmpty {
                    reviewQueue(pending)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        heading(isLive ? "Listening" : "Meeting notes")
                        Text(meeting.segments.isEmpty
                             ? "Topics, decisions, action items and questions will appear as sentences are finalized."
                             : meeting.liveNotes == nil ? "Reviewing the transcript…" : "No clear points identified yet.")
                            .font(.callout)
                            .foregroundStyle(AppTheme.inkSecondary(scheme))
                            .lineSpacing(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 14)
        }
        .foregroundStyle(AppTheme.ink(scheme))
    }

    private func reviewQueue(_ pending: [TranscriptSegment]) -> some View {
        DisclosureGroup {
            Text("These sentences stay out of the notes until you confirm or correct them.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)
            ForEach(pending.reversed()) { segment in
                VStack(alignment: .leading, spacing: 6) {
                    sourceButton(segment)
                    Text(segment.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if let alternate = segment.alternativeText {
                        heading("Second pass")
                        Text(alternate).fixedSize(horizontal: false, vertical: true)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { reviewActions(segment) }
                        VStack(alignment: .leading) { reviewActions(segment) }
                    }
                    .controlSize(.small)
                }
                .font(.system(size: 12))
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.well(scheme), in: RoundedRectangle(cornerRadius: 5))
                .padding(.bottom, 5)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle")
                Text("CHECK WORDS · \(pending.count)")
                    .font(AppTheme.monoLabel(10, weight: .bold))
            }
            .foregroundStyle(AppTheme.caution(scheme))
        }
    }

    @ViewBuilder private func reviewActions(_ segment: TranscriptSegment) -> some View {
        Button("Keep original") {
            controller.acceptTranscript(meetingID: meeting.id, segmentID: segment.id)
        }
        if let alternate = segment.alternativeText {
            Button("Use second pass") {
                controller.correctTranscript(meetingID: meeting.id, segmentID: segment.id,
                                             replacing: segment.text, with: alternate, undoManager: undoManager)
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased())
            .font(AppTheme.monoLabel(10, weight: .bold))
            .tracking(0.7)
            .foregroundStyle(AppTheme.inkSecondary(scheme))
            .accessibilityAddTraits(.isHeader)
    }

    private func section(_ title: String, items: [MeetingNote], sources: [UUID: TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            heading(items.isEmpty ? title : "\(title) · \(items.count)")
            if items.isEmpty {
                Text("None identified")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkTertiary(scheme))
            }
            ForEach(items.reversed()) { note in item(note, sources: sources) }
        }
    }

    private func item(_ note: MeetingNote, sources: [UUID: TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !note.active {
                heading("\(note.kind.rawValue) · \(note.latest.status.rawValue)")
            } else if note.kind == .proposal {
                heading("Proposed")
            } else if note.kind == .action {
                HStack(alignment: .firstTextBaseline) {
                    Label(note.owner(in: meeting) ?? "Unassigned", systemImage: "person")
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer(minLength: 3)
                    if let deadline = note.latest.deadline {
                        Text(deadline)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AppTheme.inkSecondary(scheme))
                    }
                }
            }
            Text(note.active ? (note.kind == .action ? note.taskText : note.currentText) : note.text)
                .font(.system(size: 12.5))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let last = sources[note.latest.segmentID] {
                sourceButton(last)
            }
            if note.changes.count > 1 {
                DisclosureGroup("Evidence · \(note.changes.count)") {
                    ForEach(Array(note.changes.enumerated()), id: \.offset) { _, change in
                        if let source = sources[change.segmentID] {
                            VStack(alignment: .leading, spacing: 3) {
                                sourceButton(source)
                                Text(change.text).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                    }
                }
                .font(.caption)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.well(scheme), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.hairline(scheme), lineWidth: 0.75))
    }

    private func sourceButton(_ segment: TranscriptSegment) -> some View {
        Button { onJump(segment.id) } label: {
            HStack(spacing: 4) {
                Image(systemName: "waveform")
                Text(segment.formattedTime).monospacedDigit()
                Text(meeting.speaker(for: segment.speakerId)?.label ?? "Unidentified").lineLimit(1)
                if segment.needsReview {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppTheme.caution(scheme))
                        .accessibilityLabel("Check wording")
                }
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(AppTheme.sourceLink(scheme))
        }
        .buttonStyle(.plain)
        .help(segment.needsReview ? "Check recognition at this sentence" : "Show this sentence in the transcript")
    }
}
