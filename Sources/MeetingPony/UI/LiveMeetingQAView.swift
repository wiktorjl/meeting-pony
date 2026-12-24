import AppKit
import SwiftUI

// MARK: - Full-Width Ask Workspace

struct LiveMeetingQAView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var qaJob: QAJob
    let onJump: (UUID) -> Void
    let meeting: MeetingRecord
    let isLive: Bool
    let unavailableReason: String?
    var onToast: (String, String) -> Void
    var statusBanner: AnyView? = nil

    @State private var questionDraft = ""
    @State private var lastSubmittedQuestion = ""
    @State private var copiedEntryID: UUID?

    private static let bottomAnchor = "qa-bottom-anchor"

    private var isAskingHere: Bool { qaJob.isRunning && qaJob.meetingID == meeting.id }
    private var hasTranscriptContent: Bool {
        !meeting.segments.isEmpty
    }
    private var canAsk: Bool {
        !qaJob.isRunning && hasTranscriptContent
    }

    private var quickPrompts: [(title: String, question: String)] {
        if isLive {
            return [
                ("CATCH UP", "Catch me up on what has been discussed so far, especially the last few minutes."),
                ("ACTIONS", "What action items, owners, or deadlines have come up so far?"),
                ("DECISIONS", "What decisions have been made so far?"),
                ("QUESTIONS", "What open questions or unresolved points have come up so far?")
            ]
        } else {
            return [
                ("DECISIONS", "What were the key decisions made in this meeting?"),
                ("ACTION ITEMS", "List every action item, who owns it, and any deadline mentioned."),
                ("OPEN QUESTIONS", "What questions or issues were left unresolved?"),
                ("TOP TAKEAWAYS", "What are the top 3 takeaways from this meeting?")
            ]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Aligned 34px Quick-Prompts Sub-Bar + Clear History
            DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
                if hasTranscriptContent {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(quickPrompts, id: \.title) { prompt in
                                Button {
                                    submit(prompt.question)
                                } label: {
                                    Text(prompt.title)
                                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                                        .tracking(0.5)
                                        .foregroundStyle(AppTheme.ink)
                                        .padding(.horizontal, 8)
                                        .frame(height: 22)
                                }
                                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                                .disabled(!canAsk)
                            }
                        }
                    }
                } else {
                    HardwareLED(color: isLive ? AppTheme.ledMint : AppTheme.inkTertiary, isOn: isLive, size: 5)
                    Text(isLive ? "ASK LIVE CALL" : "ASK TRANSCRIPT")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(AppTheme.inkTertiary)
                }

                Spacer(minLength: 4)

                if !meeting.qaHistory.isEmpty && !isAskingHere {
                    Button {
                        controller.clearQAHistory(meetingID: meeting.id)
                    } label: {
                        Text("CLEAR")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .tracking(0.5)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                    .help("Clear Q&A history")
                }
            }

            // Scrollable Q&A Stream
            if let statusBanner {
                statusBanner
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let reason = unavailableReason {
                            unavailableCard(reason)
                        }
                        if unavailableReason == nil && meeting.qaHistory.isEmpty && !isAskingHere && !(qaJob.error != nil && qaJob.meetingID == meeting.id) {
                            emptyState
                        } else {
                            ForEach(meeting.qaHistory) { entry in
                                qaEntryCard(entry)
                            }

                            if isAskingHere {
                                pendingCard
                            }

                            if let error = qaJob.error, qaJob.meetingID == meeting.id, !isAskingHere {
                                errorCard(error)
                            }
                        }

                        Color.clear.frame(height: 4).id(Self.bottomAnchor)
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: meeting.qaHistory.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                }
                .onChange(of: qaJob.isRunning) { _, running in
                    if running && qaJob.meetingID == meeting.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                        }
                    }
                }
            }

            if unavailableReason == nil {
                composerBar
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        LinearGradient(
                            colors: [AppTheme.subBarTop, AppTheme.subBarBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(alignment: .top) {
                        Rectangle().fill(AppTheme.seam).frame(height: 1)
                    }
            }
        }
        .onChange(of: meeting.id) { _, _ in
            copiedEntryID = nil
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        HardwareEmptyWell(
            title: hasTranscriptContent ? (isLive ? "ASK ABOUT THE LIVE CALL" : "ASK ANYTHING ABOUT THIS CALL") : "WAITING FOR SPEECH",
            message: hasTranscriptContent
                ? "Use a quick prompt above or type a question below. Answers run privately on-device."
                : "Questions become available after the first finalized sentence.",
            ledColor: hasTranscriptContent ? AppTheme.signalOrange : AppTheme.inkTertiary,
            ledOn: hasTranscriptContent
        )
    }

    private func qaEntryCard(_ entry: MeetingQAEntry) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 8) {
                Text(">")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                    .padding(.top, 1)
                Text(entry.question)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let timeLabel = entry.formattedTranscriptTime {
                    WinampTelemetryBadge(text: "@\(timeLabel)", tint: AppTheme.signalOrange)
                }
            }
            .padding(.bottom, 7)
            .overlay(alignment: .bottom) {
                EtchedSeam(axis: .horizontal)
            }

            if let edit = meeting.editedAt, edit > entry.askedAt {
                Text("Transcript edited since this answer")
                    .font(.caption)
                    .foregroundStyle(AppTheme.ledAmber)
            }
            if Self.isAbstention(entry) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AppTheme.inkTertiary)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("NOT IN TRANSCRIPT")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.inkTertiary)
                        Text(entry.answer)
                            .font(.system(size: 12.5))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.hairlineSoft.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(AppTheme.hairline, lineWidth: 1))
            } else {
                MarkdownText(text: entry.answer, citations: entry.citations ?? [], onJump: onJump)
            }

            HStack {
                Spacer()
                Button {
                    copyAnswer(entry)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedEntryID == entry.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9, weight: .bold))
                        Text(copiedEntryID == entry.id ? "COPIED" : "COPY")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                    }
                    .foregroundStyle(copiedEntryID == entry.id ? AppTheme.ledMint : AppTheme.inkSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
            }
        }
        .padding(13)
        .recessedWell(cornerRadius: 5)
    }

    private var pendingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(qaJob.question)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                Text("READING TRANSCRIPT…")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                Spacer()
                Button {
                    controller.cancelQuestion()
                } label: {
                    Text("CANCEL")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .recessedWell(cornerRadius: 3.5, accentBorder: AppTheme.signalOrange.opacity(0.5))
    }

    private func errorCard(_ message: String) -> some View {
        let badge = Self.errorBadge(for: message)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                Image(systemName: badge.icon)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(AppTheme.ledAmber)
                Text(badge.title)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.ledAmber)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                if !lastSubmittedQuestion.isEmpty {
                    Button {
                        submit(lastSubmittedQuestion)
                    } label: {
                        Text("RETRY")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                    .disabled(!canAsk)
                }
                Button {
                    qaJob.dismissError()
                } label: {
                    Text("DISMISS")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ledAmber.opacity(0.11), in: RoundedRectangle(cornerRadius: 3.5))
        .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(AppTheme.ledAmber.opacity(0.38), lineWidth: 1))
    }

    nonisolated static func isAbstention(_ entry: MeetingQAEntry) -> Bool {
        guard entry.citations?.isEmpty != false else { return false }
        let trimmed = entry.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("Not mentioned in ")
            || trimmed.hasPrefix("Not found in ")
            || trimmed.hasPrefix("I couldn’t find ")
            || trimmed.hasPrefix("I couldn't find ")
    }

    nonisolated static func errorBadge(for message: String) -> (icon: String, title: String) {
        let lower = message.lowercased()
        if lower.contains("safety filter") || lower.contains("guardrail") || lower.contains("declined") {
            return ("hand.raised.fill", "SAFETY FILTER")
        }
        if lower.contains("language") {
            return ("globe", "UNSUPPORTED LANGUAGE")
        }
        if lower.contains("context limit") || lower.contains("too long") {
            return ("text.alignleft", "CONTEXT LIMIT")
        }
        if lower.contains("temporarily busy") || lower.contains("rate") {
            return ("clock", "MODEL BUSY")
        }
        if lower.contains("model assets") || lower.contains("downloading") {
            return ("arrow.down.circle", "MODEL UNAVAILABLE")
        }
        return ("exclamationmark.triangle.fill", "COULDN’T ANSWER")
    }

    private func unavailableCard(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CUSTOM QUESTIONS UNAVAILABLE")
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .foregroundStyle(AppTheme.ink)
            Text(reason)
                .font(.callout)
                .foregroundStyle(AppTheme.inkSecondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .recessedWell(cornerRadius: 5)
    }

    private var composerBar: some View {
        let trimmed = questionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendDisabled = trimmed.isEmpty || !canAsk

        return HStack(spacing: 7) {
            HStack(spacing: 6) {
                Text(">")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)

                TextField(
                    isLive ? "Ask live call…" : "Ask a question about this call…",
                    text: $questionDraft,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(1...4)
                .disabled(!canAsk)
                .onSubmit { submit(questionDraft) }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .recessedWell(cornerRadius: 3)

            Button {
                submit(questionDraft)
            } label: {
                Image(systemName: isAskingHere ? "ellipsis" : "return")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 28)
            }
            .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
            .disabled(sendDisabled)
            .opacity(sendDisabled ? 0.42 : 1.0)
            .help("Send question (Return)")
        }
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canAsk else { return }
        lastSubmittedQuestion = trimmed
        questionDraft = ""
        controller.askQuestion(meetingID: meeting.id, question: trimmed)
    }

    private func copyAnswer(_ entry: MeetingQAEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MarkdownExport.inert(entry.answer), forType: .string)
        onToast("doc.on.doc", "Copied answer")
        copiedEntryID = entry.id
        let entryID = entry.id
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            await MainActor.run {
                if copiedEntryID == entryID { copiedEntryID = nil }
            }
        }
    }
}

// MARK: - Rich Markdown Renderer

/// Renders the Markdown the model produces: headings, checkboxes, bullet/numbered lists, quotes, rules, and inline styles.
struct MarkdownText: View {
    let text: String
    var citations: [NoteCitation] = []
    var onJump: (UUID) -> Void = { _ in }

    var body: some View {
        let references = Dictionary(grouping: citations, by: \.line)
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                lineView(line, isFirst: idx == 0)
                if let links = references[idx] {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72))], alignment: .leading, spacing: 5) {
                        ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                            TranscriptJumpChip(time: link.time) {
                                onJump(link.segmentID)
                            }
                            .help("Jump to the supporting sentence")
                        }
                    }
                    .padding(.leading, 11)
                }
            }
        }
        .font(.system(size: 13))
        .lineSpacing(3.5)
        .foregroundStyle(AppTheme.inkSecondary)
        .textSelection(.enabled)
    }

    private var lines: [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    @ViewBuilder
    private func lineView(_ raw: Substring, isFirst: Bool) -> some View {
        let indent = CGFloat(raw.prefix { $0 == " " || $0 == "\t" }.count / 2) * 14
        let line = raw.trimmingCharacters(in: .whitespaces)

        if line == "---" || line == "***" || line == "___" {
            Rectangle()
                .fill(AppTheme.hairline)
                .frame(height: 1)
                .padding(.vertical, 4)
        } else if line.hasPrefix("#") {
            let level = line.prefix { $0 == "#" }.count
            let heading = String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            Text(inline(heading))
                .font(headingFont(for: level))
                .foregroundStyle(level <= 2 ? AppTheme.ink : AppTheme.inkSecondary)
                .padding(.top, isFirst ? 0 : (level <= 2 ? 8 : 5))
                .padding(.bottom, 1)
        } else if line.hasPrefix("> ") {
            let quote = String(line.dropFirst(2))
            HStack(alignment: .top, spacing: 8) {
                Rectangle().fill(AppTheme.signalOrange).frame(width: 2)
                Text(inline(quote))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        } else if let checkbox = checkboxMarker(line) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: checkbox.checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(checkbox.checked ? AppTheme.ledMint : AppTheme.signalOrange)
                Text(inline(checkbox.rest))
                    .foregroundStyle(AppTheme.ink.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
        } else if let marker = listMarker(line) {
            HStack(alignment: .top, spacing: 7) {
                if marker.isNumbered {
                    Text(marker.symbol)
                        .font(AppTheme.monoLabel(10.5, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .padding(.top, 1.5)
                } else {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(AppTheme.signalOrange)
                        .frame(width: 4.5, height: 4.5)
                        .padding(.top, 6.5)
                }
                Text(inline(marker.rest))
                    .foregroundStyle(AppTheme.ink.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
        } else {
            Text(inline(line))
                .foregroundStyle(AppTheme.ink.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .system(size: 14.5, weight: .bold)
        case 2: return .system(size: 13.5, weight: .bold)
        default: return .system(size: 12.5, weight: .semibold)
        }
    }

    private func checkboxMarker(_ line: String) -> (checked: Bool, rest: String)? {
        for prefix in ["- [ ] ", "* [ ] "] where line.hasPrefix(prefix) {
            return (false, String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
        }
        for prefix in ["- [x] ", "- [X] ", "* [x] ", "* [X] "] where line.hasPrefix(prefix) {
            return (true, String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private func listMarker(_ line: String) -> (symbol: String, rest: String, isNumbered: Bool)? {
        for bullet in ["- ", "* ", "• "] where line.hasPrefix(bullet) {
            return ("•", line.dropFirst(bullet.count).trimmingCharacters(in: .whitespaces), false)
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") {
            return ("\(digits).", line.dropFirst(digits.count + 2).trimmingCharacters(in: .whitespaces), true)
        }
        return nil
    }

    private func inline(_ s: String) -> AttributedString { Self.inlineText(s) }

    /// Inline Markdown from the model, without clickable links. Meeting speech can steer the
    /// model, so a link is shown as text followed by its destination instead of opening on click.
    static func inlineText(_ s: String) -> AttributedString {
        let parsed = (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(s)
        var result = AttributedString()
        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            guard let url = run.link else {
                result.append(piece)
                continue
            }
            piece.link = nil
            result.append(piece)
            if String(piece.characters) != url.absoluteString {
                result.append(AttributedString(" (\(url.absoluteString))"))
            }
        }
        return result
    }
}
