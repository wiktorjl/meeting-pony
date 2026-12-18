import AppKit
import SwiftUI

/// Both the transcript and speaker history edit the same saved turn. Only the
/// words present when editing began enter the field, even during a live call.
struct EditableTranscriptText: View {
    let controller: MeetingController
    let meetingID: UUID
    let segment: TranscriptSegment
    let query: String
    @Binding var editingSegmentID: UUID?
    var liveTail: LiveCaptions?
    var accentColor: Color = AppTheme.signalOrange
    var englishOnly: Bool = false

    private static let textSize: CGFloat = 13.5
    private static let lineSpacing: CGFloat = 4.0
    @Environment(\.undoManager) private var undoManager
    @Environment(\.colorScheme) private var colorScheme
    @State private var original: String?
    @State private var editingTranslatedText = false
    @State private var clickPoint: CGPoint?
    @State private var textWidth: CGFloat = 0
    @State private var selection: TextSelection?
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var displayedText: String {
        segment.displayText(englishOnly: englishOnly)
    }

    private var activeFieldSourceText: String {
        editingTranslatedText ? (segment.translatedText ?? segment.text) : segment.text
    }

    var body: some View {
        Group {
            if let original {
                VStack(alignment: .leading, spacing: 7) {
                    TextField("Transcript text", text: $draft, selection: $selection, axis: .vertical)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit { finish(save: true) }
                        .onExitCommand { finish(save: false) }
                        .onChange(of: focused) { _, isFocused in
                            if !isFocused { finish(save: true) }
                        }
                        .task { await focusEditor() }
                        .padding(8)
                        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(AppTheme.signalOrange, lineWidth: 1.5)
                        )
                        .padding(.horizontal, -8)

                    HStack(spacing: 8) {
                        if editingTranslatedText {
                            Text("EDITING ENGLISH TRANSLATION · ORIGINAL UNCHANGED")
                                .font(AppTheme.monoLabel(8.5, weight: .semibold))
                                .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                        } else {
                            Text("SPLICE EDIT · ↵ SAVE · ESC ABORT")
                                .font(AppTheme.monoLabel(8.5, weight: .semibold))
                                .tracking(0.4)
                                .foregroundStyle(AppTheme.signalOrange)
                        }
                        Spacer()
                        Button {
                            finish(save: false)
                        } label: {
                            Text("CANCEL")
                                .font(AppTheme.monoLabel(9, weight: .bold))
                                .foregroundStyle(AppTheme.ink(colorScheme))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(HardwareKeyButtonStyle())
                        .help("Cancel edit (Esc)")

                        Button {
                            finish(save: true)
                        } label: {
                            Text("SAVE")
                                .font(AppTheme.monoLabel(9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Save correction (Return)")
                    }

                    let added = String(activeFieldSourceText.dropFirst(original.count)).trimmingCharacters(in: .whitespaces)
                    if liveTail != nil || !added.isEmpty {
                        transcript(added)
                    }
                }
            } else {
                Button(action: beginEditing) {
                    transcript(displayedText)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
                .simultaneousGesture(SpatialTapGesture().onEnded { clickPoint = $0.location })
                .accessibilityHint("Edit this transcript line")
                .help("Click to edit this line")
            }
        }
        .font(.system(size: Self.textSize))
        .lineSpacing(Self.lineSpacing)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: editingSegmentID) { _, id in
            if id != segment.id { finish(save: true) }
        }
        .onDisappear { finish(save: true) }
    }

    @ViewBuilder
    private func transcript(_ text: String) -> some View {
        if let liveTail {
            LiveTailText(committed: text, captions: liveTail, speakerId: segment.speakerId,
                         source: segment.source, accentColor: accentColor,
                         englishOnly: englishOnly)
        } else {
            HighlightedTranscriptText(source: text, query: query)
        }
    }

    private func beginEditing() {
        let editTranslation = englishOnly && segment.hasTranslation
        editingTranslatedText = editTranslation
        let source = editTranslation ? (segment.translatedText ?? segment.text) : segment.text
        original = source
        draft = source
        editingSegmentID = segment.id
    }

    private func focusEditor() async {
        await Task.yield()
        guard !Task.isCancelled else { return }
        focused = true
        await Task.yield()
        guard !Task.isCancelled, focused else { return }
        selection = TextSelection(insertionPoint: clickPoint.map(insertionPoint) ?? draft.endIndex)
    }

    /// Hit-test the displayed paragraph before the field changes its wrapping.
    private func insertionPoint(at point: CGPoint) -> String.Index {
        guard textWidth > 0 else { return draft.endIndex }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Self.lineSpacing
        let storage = NSTextStorage(string: draft, attributes: [
            .font: NSFont.systemFont(ofSize: Self.textSize), .paragraphStyle: paragraph
        ])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: textWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        var fraction: CGFloat = 0
        let offset = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard offset < storage.length else { return draft.endIndex }
        let character = (draft as NSString).rangeOfComposedCharacterSequence(at: offset)
        return String.Index(utf16Offset: fraction < 0.5 ? character.location : NSMaxRange(character), in: draft)
    }

    private func finish(save: Bool) {
        guard let original else { return }
        let wasTranslation = editingTranslatedText
        self.original = nil
        editingTranslatedText = false
        clickPoint = nil
        selection = nil
        if editingSegmentID == segment.id { editingSegmentID = nil }
        if save {
            controller.correctTranscript(meetingID: meetingID, segmentID: segment.id,
                                         replacing: original, with: draft,
                                         editingTranslation: wasTranslation, undoManager: undoManager)
        }
    }
}

struct HighlightedTranscriptText: View {
    let source: String
    let query: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View { Text(highlightedText) }

    private var highlightedText: AttributedString {
        var attributed = AttributedString(source)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attributed }

        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart...].range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]),
              range.upperBound > searchStart {
            attributed[range].backgroundColor = AppTheme.signalOrange.opacity(colorScheme == .dark ? 0.34 : 0.24)
            attributed[range].foregroundColor = AppTheme.ink(colorScheme)
            searchStart = range.upperBound
        }
        return attributed
    }
}

/// The newest line's committed text plus, while the same person keeps talking, their live words with an OLED block cursor.
private struct LiveTailText: View {
    let committed: String
    @ObservedObject var captions: LiveCaptions
    let speakerId: UUID
    let source: AudioChannelSource
    let accentColor: Color
    var englishOnly: Bool = false

    var body: some View {
        let matching = captions.items.first { $0.speakerId == speakerId && $0.source == source }
        if let matching {
            let cursorSegment = Text(" ▌").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(AppTheme.signalOrange)
            if let live = matching.displayText(englishOnly: englishOnly) {
                let liveSegment = Text(committed.isEmpty ? live : " " + live).foregroundStyle(.secondary)
                Text("\(committed)\(liveSegment)\(cursorSegment)")
            } else {
                let pending = Text(committed.isEmpty ? "Translating…" : " Translating…").italic().foregroundStyle(.tertiary)
                Text("\(committed)\(pending)\(cursorSegment)")
            }
        } else if !committed.isEmpty {
            Text(committed)
        }
    }
}
