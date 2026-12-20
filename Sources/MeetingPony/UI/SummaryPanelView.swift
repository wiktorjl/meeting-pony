import AppKit
import SwiftUI

/// Full-width Summary & Ask workspace for Expanded Review Mode (no 3rd-column squeeze).
struct SummaryPanelView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var job: SummaryJob
    @ObservedObject var qaJob: QAJob
    let onJump: (UUID) -> Void
    let meeting: MeetingRecord
    let isLive: Bool
    var mode: DeckDetailTab = .summary
    var onToast: (String, String) -> Void = { _, _ in }

    @AppStorage("summaryTemplateID") private var templateID = SummaryTemplate.default.id
    @AppStorage("customSummaryPrompt") private var customPrompt = ""
    @State private var copiedRecently = false

    private static let customID = "custom"

    private var isCustom: Bool { templateID == Self.customID }
    private var template: SummaryTemplate {
        SummaryTemplate.all.first { $0.id == templateID } ?? .default
    }
    private var systemPrompt: String { isCustom ? customPrompt : template.systemPrompt }
    private var isRunningHere: Bool { job.isRunning && job.meetingID == meeting.id }
    private var unavailableReason: String? { MeetingSummarizer.unavailableReason }

    private var canGenerate: Bool {
        !job.isRunning
            && !meeting.segments.isEmpty
            && !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!isCustom || unavailableReason == nil)
    }

    var body: some View {
        Group {
            if mode == .ask {
                LiveMeetingQAView(
                    controller: controller,
                    qaJob: qaJob,
                    onJump: onJump,
                    meeting: meeting,
                    isLive: isLive && !controller.phase.isPaused,
                    unavailableReason: unavailableReason,
                    onToast: onToast
                )
            } else {
                summaryWorkspace
            }
        }
        .background(AppTheme.surfacePrimary)
        .onChange(of: meeting.id) { _, _ in
            copiedRecently = false
        }
    }

    // MARK: - Summary Workspace

    private var summaryWorkspace: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact Template Bar + Generate / Copy Actions
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(SummaryTemplate.all) { tmpl in
                                templatePill(id: tmpl.id, title: shortLabel(for: tmpl))
                            }
                            templatePill(id: Self.customID, title: "Custom")
                        }
                    }

                    Spacer(minLength: 6)

                    if let summary = meeting.summary, !isRunningHere {
                        Button {
                            copySummary(summary.text)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 9.5, weight: .bold))
                                Text(copiedRecently ? "COPIED" : "COPY")
                                    .font(AppTheme.monoLabel(9, weight: .bold))
                            }
                            .foregroundStyle(copiedRecently ? AppTheme.ledMint : AppTheme.inkSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                        }
                        .buttonStyle(HardwareKeyButtonStyle())
                        .help("Copy summary text")
                    }

                    Button {
                        controller.summarize(
                            meetingID: meeting.id,
                            templateName: isCustom ? "Custom prompt" : template.name,
                            systemPrompt: systemPrompt
                        )
                    } label: {
                        HStack(spacing: 6) {
                            if isRunningHere {
                                ProgressView().controlSize(.mini).tint(.white)
                                Text("GENERATING…")
                                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                            } else {
                                Text(generateButtonTitle)
                                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                                Text("⌘↩")
                                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                                    .opacity(0.8)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 26)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canGenerate)
                    .opacity(canGenerate ? 1.0 : 0.45)
                }

                if isCustom {
                    TextEditor(text: $customPrompt)
                        .font(.system(size: 12.5))
                        .scrollContentBackground(.hidden)
                        .foregroundStyle(AppTheme.ink)
                        .padding(8)
                        .frame(minHeight: 68, maxHeight: 112)
                        .recessedWell(cornerRadius: 4.5)
                        .overlay(alignment: .topLeading) {
                            if customPrompt.isEmpty {
                                Text("Write a custom summary prompt, e.g. “List every technical risk and owner.”")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.inkTertiary)
                                    .padding(12)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(Color(hex: "#1A1D24"))
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppTheme.hairline).frame(height: 1)
            }

            // Full-Width Readable Summary Document
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    summaryResult
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isCustom)
    }

    private func templatePill(id: String, title: String) -> some View {
        let active = templateID == id
        return Button {
            templateID = id
        } label: {
            HStack(spacing: 4.5) {
                HardwareLED(color: AppTheme.signalOrange, isOn: active, size: 4.5)
                Text(title)
                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? AppTheme.ink : AppTheme.inkSecondary)
            }
            .padding(.horizontal, 8.5)
            .frame(height: 25)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: active ? .active : .standard, cornerRadius: 4))
    }

    private func shortLabel(for template: SummaryTemplate) -> String {
        switch template.id {
        case "notes": return "Notes"
        case "actions": return "Actions"
        case "brief": return "Brief"
        case "minutes": return "Minutes"
        case "email": return "Email"
        default: return template.name
        }
    }

    private var generateButtonTitle: String {
        if isLive {
            return meeting.summary == nil ? "SUMMARIZE SO FAR" : "UPDATE"
        }
        return meeting.summary == nil ? "GENERATE" : "REGENERATE"
    }

    @ViewBuilder
    private var summaryResult: some View {
        if isRunningHere {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5.5, pulsing: true)
                    Text(job.text.isEmpty ? "READING TRANSCRIPT…" : "WRITING SUMMARY…")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                }
                if !job.text.isEmpty {
                    MarkdownText(text: job.text)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .recessedWell(cornerRadius: 5, accentBorder: AppTheme.signalOrange.opacity(0.5))
        } else if let error = job.error, job.meetingID == meeting.id {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                    Text("SUMMARY FAILED")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                }
                Text(error)
                    .font(.callout)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .textSelection(.enabled)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.ledAmber.opacity(0.11), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.ledAmber.opacity(0.38), lineWidth: 1))
        } else if let summary = meeting.summary {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(summary.templateName.uppercased())
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .tracking(0.7)
                        .foregroundStyle(AppTheme.signalOrange)
                    Spacer()
                    Text(summary.generatedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(AppTheme.monoLabel(9, weight: .medium))
                        .foregroundStyle(AppTheme.inkTertiary)
                }
                .padding(.bottom, 8)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
                }

                if meeting.summaryPredatesEdits {
                    HStack(spacing: 7) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                        Text("Transcript was edited after this summary was generated. Regenerate to include your edits.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.ledAmber)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.ledAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }

                MarkdownText(text: summary.text, citations: summary.citations ?? [], onJump: onJump)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .recessedWell(cornerRadius: 5)
        } else if isCustom, let reason = unavailableReason {
            VStack(alignment: .leading, spacing: 6) {
                Text("CUSTOM SUMMARY UNAVAILABLE")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.ink)
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .recessedWell(cornerRadius: 5)
        } else if meeting.segments.isEmpty {
            VStack(spacing: 6) {
                Text("NO TRANSCRIPT YET")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.inkTertiary)
                Text("Once speech is transcribed, generate a private on-device summary here.")
                    .font(.callout)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .recessedWell(cornerRadius: 5)
        } else {
            VStack(spacing: 8) {
                Text("READY TO SUMMARIZE")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.ink)
                Text("Choose a template to summarize your meeting notes (⌘↩). Custom prompts use Apple Intelligence.")
                    .font(.callout)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .padding(.horizontal, 16)
            .recessedWell(cornerRadius: 5)
        }
    }

    private func copySummary(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MarkdownExport.inert(text), forType: .string)
        onToast("doc.on.doc", "Copied summary")
        withAnimation(.easeOut(duration: 0.15)) {
            copiedRecently = true
        }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.15)) {
                    copiedRecently = false
                }
            }
        }
    }
}

// MARK: - Full-Width Ask Workspace

private struct LiveMeetingQAView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var qaJob: QAJob
    let onJump: (UUID) -> Void
    let meeting: MeetingRecord
    let isLive: Bool
    let unavailableReason: String?
    var onToast: (String, String) -> Void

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
                ("Catch me up", "Catch me up on what has been discussed so far, especially the last few minutes."),
                ("Action items", "What action items, owners, or deadlines have come up so far?"),
                ("Decisions", "What decisions have been made so far?"),
                ("Open questions", "What open questions or unresolved points have come up so far?")
            ]
        } else {
            return [
                ("Decisions", "What were the key decisions made in this meeting?"),
                ("Action items", "List every action item, who owns it, and any deadline mentioned."),
                ("Open questions", "What questions or issues were left unresolved?"),
                ("Top takeaways", "What are the top 3 takeaways from this meeting?")
            ]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Compact Quick-Prompts Strip + Clear History
            HStack(spacing: 6) {
                if hasTranscriptContent {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            ForEach(quickPrompts, id: \.title) { prompt in
                                Button {
                                    submit(prompt.question)
                                } label: {
                                    Text(prompt.title)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(AppTheme.ink)
                                        .padding(.horizontal, 9)
                                        .frame(height: 25)
                                }
                                .buttonStyle(HardwareKeyButtonStyle())
                                .disabled(!canAsk)
                            }
                        }
                    }
                } else {
                    Text(isLive ? "ASK LIVE CALL" : "ASK TRANSCRIPT")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(AppTheme.inkTertiary)
                }

                Spacer(minLength: 4)

                if !meeting.qaHistory.isEmpty && !isAskingHere {
                    Button {
                        controller.clearQAHistory(meetingID: meeting.id)
                    } label: {
                        Text("CLEAR")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .help("Clear Q&A history")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color(hex: "#1A1D24"))
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppTheme.hairline).frame(height: 1)
            }

            // Scrollable Q&A Stream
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
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color(hex: "#1A1D24"))
                    .overlay(alignment: .top) {
                        Rectangle().fill(AppTheme.hairline).frame(height: 1)
                    }
            }
        }
        .onChange(of: meeting.id) { _, _ in
            copiedEntryID = nil
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 6) {
            Text(hasTranscriptContent ? (isLive ? "ASK ABOUT THE LIVE CALL" : "ASK ANYTHING ABOUT THIS CALL") : "WAITING FOR SPEECH")
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(AppTheme.ink)
            Text(hasTranscriptContent
                 ? "Use a quick prompt above or type a question below. Answers run privately on-device."
                 : "Questions become available after the first finalized sentence.")
                .font(.callout)
                .foregroundStyle(AppTheme.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .padding(.horizontal, 16)
        .recessedWell(cornerRadius: 5)
    }

    private func qaEntryCard(_ entry: MeetingQAEntry) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 8) {
                Text(entry.question)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let timeLabel = entry.formattedTranscriptTime {
                    Text("@\(timeLabel)")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(AppTheme.selectedTint, in: RoundedRectangle(cornerRadius: 3))
                }
            }
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
            }

            if let edit = meeting.editedAt, edit > entry.askedAt {
                Text("Transcript edited since this answer")
                    .font(.caption)
                    .foregroundStyle(AppTheme.ledAmber)
            }
            MarkdownText(text: entry.answer, citations: entry.citations ?? [], onJump: onJump)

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
                Button("Cancel") { controller.cancelQuestion() }.controlSize(.small)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .recessedWell(cornerRadius: 5, accentBorder: AppTheme.signalOrange.opacity(0.5))
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                Text("COULDN’T ANSWER")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.ledAmber)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if !lastSubmittedQuestion.isEmpty {
                    Button {
                        submit(lastSubmittedQuestion)
                    } label: {
                        Text("RETRY")
                            .font(AppTheme.monoLabel(9, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
                    .disabled(!canAsk)
                }
                Button("Dismiss") { qaJob.dismissError() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ledAmber.opacity(0.11), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.ledAmber.opacity(0.38), lineWidth: 1))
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
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .recessedWell(cornerRadius: 4.5)

            Button {
                submit(questionDraft)
            } label: {
                Image(systemName: isAskingHere ? "ellipsis" : "return")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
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
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 66))], alignment: .leading, spacing: 4) {
                        ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                            Button { onJump(link.segmentID) } label: {
                                Label(link.time, systemImage: "waveform")
                                    .font(AppTheme.monoLabel(10, weight: .medium))
                                    .foregroundStyle(AppTheme.ledBlue)
                            }
                            .buttonStyle(.plain)
                            .help("Jump to the supporting sentence")
                        }
                    }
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
