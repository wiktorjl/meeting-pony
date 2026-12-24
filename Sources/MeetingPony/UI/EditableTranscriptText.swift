import AppKit
import SwiftUI

/// Both the transcript and speaker history edit the same saved turn. Only the
/// words present when editing began enter the field, even during a live call.
struct EditableTranscriptText: View {
    let controller: MeetingController
    let meetingID: UUID
    let segment: TranscriptSegment
    var paragraph: TranscriptParagraph? = nil
    let query: String
    @Binding var editingSegmentID: UUID?
    var liveTail: LiveCaptions?
    var accentColor: Color = AppTheme.signalOrange
    var englishOnly: Bool = false
    var fontSize: CGFloat = 13.5

    private static let lineSpacing: CGFloat = 3.5
    @Environment(\.undoManager) private var undoManager
    @State private var original: String?
    @State private var editedLineID: UUID?
    @State private var caretOffset: Int?
    @State private var editingTranslatedText = false
    @State private var clickPoint: CGPoint?
    @State private var textWidth: CGFloat = 0
    @State private var selection: TextSelection?
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var lines: [TranscriptSegment] { paragraph?.lines ?? [segment] }

    private func displayedText(_ sentences: ArraySlice<TranscriptSegment>) -> String {
        sentences.map { $0.displayText(englishOnly: englishOnly) }.joined(separator: " ")
    }

    var body: some View {
        Group {
            if let original, let index = lines.firstIndex(where: { $0.id == editedLineID }) {
                let active = lines[index]
                let source = editingTranslatedText ? (active.translatedText ?? active.text) : active.text
                VStack(alignment: .leading, spacing: 6) {
                    if index > 0 {
                        HighlightedTranscriptText(source: displayedText(lines[..<index]), query: query)
                    }
                    TextField("Transcript text", text: $draft, selection: $selection, axis: .vertical)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit { finish(save: true) }
                        .onExitCommand { finish(save: false) }
                        .onChange(of: focused) { _, isFocused in
                            if !isFocused { finish(save: true) }
                        }
                        .task { await focusEditor() }
                        .padding(7)
                        .recessedWell(cornerRadius: 3, accentBorder: AppTheme.signalOrange)
                        .padding(.horizontal, -7)

                    HStack(spacing: 8) {
                        Text(editingTranslatedText
                             ? "EDITING ENGLISH TRANSLATION · ORIGINAL UNCHANGED"
                             : "RETURN TO SAVE · ESC TO CANCEL")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .tracking(0.5)
                            .foregroundStyle(AppTheme.inkTertiary)
                        Spacer()
                        Button {
                            finish(save: false)
                        } label: {
                            Text("CANCEL")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.inkSecondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                        .help("Cancel edit (Esc)")

                        Button {
                            finish(save: true)
                        } label: {
                            Text("SAVE")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Save correction (Return)")
                    }

                    let added = String(source.dropFirst(original.count)).trimmingCharacters(in: .whitespaces)
                    let rest = displayedText(lines[(index + 1)...])
                    if liveTail != nil || !added.isEmpty || !rest.isEmpty {
                        transcript([added, rest].filter { !$0.isEmpty }.joined(separator: " "))
                    }
                }
            } else {
                Button { DispatchQueue.main.async { beginEditing() } } label: {
                    transcript(displayedText(lines[...]))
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
        .font(.system(size: fontSize))
        .lineSpacing(Self.lineSpacing)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: editingSegmentID) { _, id in
            if id != editedLineID { finish(save: true) }
        }
        .onDisappear { finish(save: true) }
    }

    @ViewBuilder
    private func transcript(_ text: String) -> some View {
        if let liveTail {
            LiveTailText(committed: text, captions: liveTail, speakerId: segment.speakerId,
                         source: segment.source, accentColor: accentColor,
                         englishOnly: englishOnly, fontSize: fontSize)
        } else {
            HighlightedTranscriptText(source: text, query: query)
        }
    }

    private func beginEditing() {
        let offset = clickPoint.flatMap { characterOffset(at: $0, in: displayedText(lines[...])) }
        let hit = offset.flatMap { paragraph?.following.isEmpty == false ? paragraph?.sentence(at: $0) : nil }
        let line = hit?.line ?? segment
        caretOffset = hit?.offset ?? offset
        editedLineID = line.id
        let editTranslation = englishOnly && line.hasTranslation
        editingTranslatedText = editTranslation
        let source = editTranslation ? (line.translatedText ?? line.text) : line.text
        original = source
        draft = source
        editingSegmentID = line.id
    }

    private func focusEditor() async {
        await Task.yield()
        guard !Task.isCancelled else { return }
        focused = true
        await Task.yield()
        guard !Task.isCancelled, focused else { return }
        let offset = min(caretOffset ?? draft.utf16.count, draft.utf16.count)
        selection = TextSelection(insertionPoint: String.Index(utf16Offset: offset, in: draft))
    }

    private func characterOffset(at point: CGPoint, in text: String) -> Int? {
        guard textWidth > 0 else { return nil }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = Self.lineSpacing
        let storage = NSTextStorage(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize), .paragraphStyle: paragraph
        ])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: textWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        var fraction: CGFloat = 0
        let offset = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard offset < storage.length else { return storage.length }
        let character = (text as NSString).rangeOfComposedCharacterSequence(at: offset)
        return fraction < 0.5 ? character.location : NSMaxRange(character)
    }

    private func finish(save: Bool) {
        guard let original, let editedLineID else { return }
        self.editedLineID = nil
        caretOffset = nil
        let wasTranslation = editingTranslatedText
        self.original = nil
        editingTranslatedText = false
        clickPoint = nil
        selection = nil
        if editingSegmentID == editedLineID { editingSegmentID = nil }
        if save {
            controller.correctTranscript(meetingID: meetingID, segmentID: editedLineID,
                                         replacing: original, with: draft,
                                         editingTranslation: wasTranslation, undoManager: undoManager)
        }
    }
}

struct HighlightedTranscriptText: View {
    let source: String
    let query: String

    var body: some View { Text(highlightedText) }

    private var highlightedText: AttributedString {
        var attributed = AttributedString(source)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attributed }

        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart...].range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive]),
              range.upperBound > searchStart {
            attributed[range].backgroundColor = AppTheme.signalOrange.opacity(0.32)
            attributed[range].foregroundColor = AppTheme.ink
            searchStart = range.upperBound
        }
        return attributed
    }
}

private struct LiveTailText: View {
    let committed: String
    @ObservedObject var captions: LiveCaptions
    let speakerId: UUID
    let source: AudioChannelSource
    let accentColor: Color
    var englishOnly: Bool = false
    var fontSize: CGFloat = 13.5

    var body: some View {
        let matching = captions.items.first { $0.speakerId == speakerId && $0.source == source }
        if let matching {
            let cursor = Text(" ▌")
                .font(.system(size: max(10, fontSize - 1.5), weight: .bold, design: .monospaced))
                .foregroundStyle(AppTheme.signalOrange)
            if let live = matching.displayText(englishOnly: englishOnly) {
                let liveSegment = Text(committed.isEmpty ? live : " " + live).foregroundStyle(AppTheme.inkSecondary)
                Text("\(committed)\(liveSegment)\(cursor)")
            } else {
                let pending = Text(committed.isEmpty ? "Translating…" : " Translating…").italic().foregroundStyle(AppTheme.inkTertiary)
                Text("\(committed)\(pending)\(cursor)")
            }
        } else if !committed.isEmpty {
            Text(committed)
        }
    }
}
