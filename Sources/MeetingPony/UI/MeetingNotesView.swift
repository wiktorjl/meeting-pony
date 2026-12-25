import SwiftUI

/// A note being typed. It is about the moment typing began, not the moment it was finished.
struct NoteDraft: Equatable {
    var text = ""
    var time: TimeInterval?
}

/// The user's own notes about one meeting.
struct MeetingNotesView: View {
    let controller: MeetingController
    let meeting: MeetingRecord
    let isLive: Bool
    let compact: Bool
    @Binding var draft: NoteDraft
    @Binding var target: UUID?
    @Binding var focus: DeckFocus?
    /// Shows a transcript line.
    let onJump: (UUID) -> Void

    @State private var editingID: UUID?
    @Environment(\.undoManager) private var undoManager

    private static let bottomID = "notes-bottom"

    var body: some View {
        VStack(spacing: 0) {
            if !compact {
                DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
                    HardwareLED(color: isLive ? AppTheme.ledMint : AppTheme.signalOrange, isOn: true, size: 5)
                    Text("MY NOTES")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(AppTheme.inkSecondary)
                    Spacer(minLength: 0)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if meeting.userNotes.isEmpty {
                            HardwareEmptyWell(
                                title: "NO NOTES YET",
                                message: isLive
                                    ? "Type below. Each note keeps the time you started writing it."
                                    : "Type below. Your notes appear in Summary, search, Ask and exports."
                            )
                        }
                        ForEach(meeting.userNotes) { note in
                            NoteRow(
                                note: note,
                                isTarget: target == note.id,
                                isEditing: Binding(get: { editingID == note.id }, set: { editingID = $0 ? note.id : nil }),
                                onOpenTime: openAction(for: note),
                                opensAudio: controller.canReplay(meeting.id),
                                onSave: { controller.updateNote(note.id, in: meeting.id, text: $0, undoManager: undoManager) },
                                onDelete: { controller.deleteNote(note.id, in: meeting.id, undoManager: undoManager) }
                            )
                            .id(note.id)
                        }
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, compact ? 10 : 18)
                    .padding(.vertical, compact ? 8 : 14)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: meeting.userNotes) { old, new in
                    // A note about an earlier moment is inserted above, so scroll to wherever it went.
                    guard new.count > old.count, let added = new.first(where: { note in !old.contains { $0.id == note.id } }) else { return }
                    proxy.scrollTo(added.id, anchor: .center)
                }
                .task(id: target) {
                    guard let id = target else { return }
                    proxy.scrollTo(id, anchor: .center)
                    try? await Task.sleep(for: .seconds(3))
                    if target == id { target = nil }
                }
            }
            composer
        }
        .background(AppTheme.surfacePrimary)
    }

    /// A note's time plays the recording, or shows the transcript line from that moment.
    private func openAction(for note: UserNote) -> (() -> Void)? {
        guard let time = note.time else { return nil }
        if controller.canReplay(meeting.id) { return { controller.playAudio(meeting.id, from: time) } }
        guard let line = meeting.segments.last(where: { $0.startTime <= time }) ?? meeting.segments.first else { return nil }
        return { onJump(line.id) }
    }

    private var composer: some View {
        HStack(spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                DraftTime(controller: controller, clock: controller.meters.clock, player: controller.replay,
                          meetingID: meeting.id, isLive: isLive, draft: draft)
                TextField("Add a note…", text: Binding(get: { draft.text }, set: edit), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: compact ? 11.5 : 12.5))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1...6)
                    .deckFocus(.note, $focus)
                    .onSubmit(add)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .recessedWell(cornerRadius: 3)

            Button(action: add) {
                Text("ADD")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 27)
            }
            .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
            .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Add note (Return). Option-Return starts a new line.")
        }
        .padding(.horizontal, compact ? 7 : 14)
        .padding(.vertical, 8)
        .background(LinearGradient(colors: [AppTheme.subBarTop, AppTheme.subBarBottom], startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(AppTheme.seam).frame(height: 1) }
    }

    private func edit(_ text: String) {
        if text.isEmpty {
            draft = NoteDraft()
        } else {
            if draft.text.isEmpty { draft.time = controller.noteTime(for: meeting.id) }
            draft.text = text
        }
    }

    private func add() {
        guard !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        controller.addNote(draft.text, to: meeting.id, at: draft.time, undoManager: undoManager)
        draft = NoteDraft()
        focus = .note
    }
}

/// The time the note will get. Observes the clocks itself so the list doesn't redraw every second.
private struct DraftTime: View {
    let controller: MeetingController
    @ObservedObject var clock: LiveClock
    @ObservedObject var player: ReplayPlayer
    let meetingID: UUID
    let isLive: Bool
    let draft: NoteDraft

    var body: some View {
        let time = draft.text.isEmpty ? controller.noteTime(for: meetingID) : draft.time
        if let time {
            Text(MeetingRecord.formatDuration(time))
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(draft.text.isEmpty ? AppTheme.inkTertiary : AppTheme.signalOrange)
                .fixedSize()
        }
    }
}

private struct NoteRow: View {
    let note: UserNote
    let isTarget: Bool
    @Binding var isEditing: Bool
    let onOpenTime: (() -> Void)?
    let opensAudio: Bool
    let onSave: (String) -> Void
    let onDelete: () -> Void

    @State private var text = ""
    @State private var isHovered = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            if let time = note.formattedTime {
                TranscriptJumpChip(time: time) { onOpenTime?() }
                    .disabled(onOpenTime == nil)
                    .help(opensAudio ? "Play from here" : "Show this moment in the transcript")
            }
            if isEditing {
                TextField("Note", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(save)
                    .onExitCommand { isEditing = false }
                    .onChange(of: focused) { _, now in if !now && isEditing { save() } }
                    .onAppear {
                        text = note.text
                        DispatchQueue.main.async { focused = true }
                    }
            } else {
                Text(note.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { isEditing = true }
                    .help("Click to edit")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Edits this note")
            }
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(AppTheme.inkTertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered && !isEditing ? 1 : 0)
            .help("Delete note (⌘Z to undo)")
            .accessibilityLabel("Delete note")
        }
        .font(.system(size: 13))
        .foregroundStyle(AppTheme.ink.opacity(0.92))
        .padding(10)
        .recessedWell(cornerRadius: 3.5, accentBorder: isTarget || isEditing ? AppTheme.signalOrange.opacity(0.6) : nil)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Edit Note") { isEditing = true }
            Button("Delete Note", role: .destructive, action: onDelete)
        }
    }

    private func save() {
        isEditing = false
        onSave(text)
    }
}
