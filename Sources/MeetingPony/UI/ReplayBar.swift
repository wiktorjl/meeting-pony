import SwiftUI

// MARK: - Keyboard focus from menu commands

/// The text fields a menu command can send the cursor to.
enum DeckFocus: Hashable {
    case search, ask, askAll, note
}

private struct DeckFocusModifier: ViewModifier {
    let field: DeckFocus
    @Binding var request: DeckFocus?
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focused($focused)
            // Also runs when the field first appears, after a command switched to its tab.
            .task(id: request) {
                guard request == field else { return }
                try? await Task.sleep(for: .milliseconds(30))
                guard !Task.isCancelled else { return }
                focused = true
                request = nil
            }
    }
}

extension View {
    func deckFocus(_ field: DeckFocus, _ request: Binding<DeckFocus?>) -> some View {
        modifier(DeckFocusModifier(field: field, request: request))
    }
}

// MARK: - Replay controls

/// Transport for a meeting's saved audio. Only this bar redraws as the position moves.
struct ReplayBar: View {
    @ObservedObject var player: ReplayPlayer
    @ObservedObject var controller: MeetingController
    let meeting: MeetingRecord
    let compact: Bool
    @State private var dragging: Double?

    private var isOpen: Bool { player.meetingID == meeting.id }
    private var ready: Bool { controller.canReplay(meeting.id) }
    private var duration: TimeInterval { isOpen ? player.duration : meeting.durationSeconds }
    private var position: TimeInterval { dragging.map { $0 * duration } ?? (isOpen ? player.position : 0) }
    private var isPlaying: Bool { isOpen && player.isPlaying }

    var body: some View {
        HStack(spacing: compact ? 5 : 8) {
            if controller.preparingAudioIDs.contains(meeting.id) {
                ProgressView().controlSize(.mini)
                Text("SAVING AUDIO…")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(AppTheme.inkSecondary)
                Spacer(minLength: 0)
            } else {
                key(isPlaying ? "pause.fill" : "play.fill", label: isPlaying ? "Pause audio" : "Play audio", hint: "⌘P",
                    tint: isPlaying ? AppTheme.ledMint : AppTheme.ink) { controller.toggleReplay(meeting.id) }
                if !compact {
                    key("gobackward.15", label: "Back 15 seconds", hint: "⌥⌘←") { skip(-15) }
                    key("goforward.15", label: "Forward 15 seconds", hint: "⌥⌘→") { skip(15) }
                }
                time(position)
                scrubber
                time(duration)
                Button { player.cycleRate() } label: {
                    Text("\(Double(player.rate).formatted(.number.precision(.fractionLength(0...2))))×")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(player.rate == 1 ? AppTheme.inkSecondary : AppTheme.activeHighlight)
                        .frame(width: 36, height: 22)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                .help("Playback speed")
                .accessibilityLabel("Playback speed")
                .accessibilityValue("\(player.rate.formatted()) times")
            }
        }
        .padding(.horizontal, compact ? 7 : 14)
        .frame(height: 34)
        .background(LinearGradient(colors: [AppTheme.subBarTop, AppTheme.subBarBottom], startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .bottom) { Rectangle().fill(AppTheme.seam).frame(height: 1) }
        .disabled(!ready)
        .help(ready ? "" : "Replay is available when nothing is being recorded")
    }

    private func skip(_ seconds: TimeInterval) {
        controller.seekReplay(meeting.id, to: position + seconds)
    }

    private func time(_ seconds: TimeInterval) -> some View {
        Text(MeetingRecord.formatDuration(seconds))
            .font(AppTheme.monoLabel(9.5, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(isPlaying ? AppTheme.oledGreen : AppTheme.inkSecondary)
            .fixedSize()
    }

    private var scrubber: some View {
        WinampProgressSlider(progress: duration > 0 ? position / duration : 0, height: 11)
            .frame(maxWidth: .infinity)
            .overlay {
                GeometryReader { geo in
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { dragging = fraction($0.location.x, width: geo.size.width) }
                            .onEnded { value in
                                controller.seekReplay(meeting.id, to: fraction(value.location.x, width: geo.size.width) * duration)
                                dragging = nil
                            })
                }
            }
            .accessibilityElement()
            .accessibilityHidden(false)
            .accessibilityLabel("Position in the recording")
            .accessibilityValue("\(MeetingRecord.formatDuration(position)) of \(MeetingRecord.formatDuration(duration))")
            .accessibilityAdjustableAction { skip($0 == .increment ? 15 : -15) }
    }

    /// The slider's thumb is 14 points wide, and the pointer holds its middle.
    private func fraction(_ x: CGFloat, width: CGFloat) -> Double {
        Double(max(0, min(1, (x - 7) / max(1, width - 14))))
    }

    private func key(_ symbol: String, label: String, hint: String, tint: Color = AppTheme.inkSecondary,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 22)
        }
        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
        .help("\(label) (\(hint))")
        .accessibilityLabel(label)
    }
}

/// Marks the paragraph being played. Each row observes only the current line, not the position.
struct ReplayHighlight: View {
    @ObservedObject var cursor: ReplayCursor
    let lines: [TranscriptSegment]

    var body: some View {
        if let id = cursor.segmentID, lines.contains(where: { $0.id == id }) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(AppTheme.ledMint.opacity(0.10))
                .overlay(alignment: .leading) {
                    Rectangle().fill(AppTheme.ledMint).frame(width: 2).padding(.vertical, 3)
                }
        }
    }
}

/// Reports each new line while audio plays, without redrawing the transcript.
struct ReplayFollower: View {
    @ObservedObject var player: ReplayPlayer
    @ObservedObject var cursor: ReplayCursor
    let onStart: () -> Void
    let onLine: (UUID) -> Void

    var body: some View {
        Color.clear
            .onChange(of: player.isPlaying) { _, playing in if playing { onStart() } }
            .onChange(of: cursor.segmentID) { _, id in
                if player.isPlaying, let id { onLine(id) }
            }
    }
}
