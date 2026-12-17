import AppKit
import SwiftUI

/// Right-hand AI inspector: live & recorded Q&A ("Ask") plus templated/custom summaries ("Summary").
struct SummaryPanelView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var job: SummaryJob
    @ObservedObject var qaJob: QAJob
    let liveCaptions: LiveCaptions
    let meeting: MeetingRecord
    let isLive: Bool
    var onToast: (String, String) -> Void = { _, _ in }

    enum InspectorTab: String, CaseIterable {
        case ask
        case summary

        var label: String {
            switch self {
            case .ask: return "Ask"
            case .summary: return "Summary"
            }
        }

        var icon: String {
            switch self {
            case .ask: return "bubble.left.and.text.bubble.right"
            case .summary: return "sparkles"
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("summaryTemplateID") private var templateID = SummaryTemplate.default.id
    @AppStorage("customSummaryPrompt") private var customPrompt = ""
    @State private var selectedTab: InspectorTab = .summary
    @State private var copiedRecently = false

    private static let customID = "custom"

    private var isCustom: Bool { templateID == Self.customID }
    private var template: SummaryTemplate {
        SummaryTemplate.all.first { $0.id == templateID } ?? .default
    }
    private var systemPrompt: String { isCustom ? customPrompt : template.systemPrompt }
    private var isRunningHere: Bool { job.isRunning && job.meetingID == meeting.id }
    private var isAskingHere: Bool { qaJob.isRunning && qaJob.meetingID == meeting.id }
    private var unavailableReason: String? { MeetingSummarizer.unavailableReason }

    private var canGenerate: Bool {
        !job.isRunning
            && !meeting.segments.isEmpty
            && !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && unavailableReason == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Inspector Header
            HStack(spacing: 8) {
                Image(systemName: selectedTab == .ask ? "bubble.left.and.text.bubble.right.fill" : "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [AppTheme.brandAccent, Color(hex: "#8B5CF6")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Text(selectedTab == .ask ? "Ask" : "Summary")
                    .font(.system(size: 23, weight: .semibold, design: .serif))
                    .accessibilityAddTraits(.isHeader)

                if isLive && controller.phase.isPaused {
                    Label("Paused", systemImage: "pause.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                } else if isLive {
                    HStack(spacing: 4) {
                        PulsingRecordingDot(size: 4.5)
                        Text("Live")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppTheme.recordingRed)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(AppTheme.recordingRed.opacity(0.11), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(AppTheme.recordingRed.opacity(0.24), lineWidth: 1)
                    )
                }

                Spacer()

                if selectedTab == .summary, let summary = meeting.summary, !isRunningHere {
                    Button {
                        copySummary(summary.text)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                            Text(copiedRecently ? "Copied" : "Copy")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(copiedRecently ? .green : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(AppTheme.cardFill(colorScheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Copy summary text")
                } else if selectedTab == .ask, !meeting.qaHistory.isEmpty, !isAskingHere {
                    Button {
                        controller.clearQAHistory(meetingID: meeting.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 10.5, weight: .medium))
                            Text("Clear")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(AppTheme.cardFill(colorScheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Clear Q&A history for this meeting")
                }
            }

            // Mode Switcher (Ask | Summary)
            InspectorModePicker(selectedTab: $selectedTab, qaCount: meeting.qaHistory.count)

            if selectedTab == .ask {
                LiveMeetingQAView(
                    controller: controller,
                    qaJob: qaJob,
                    liveCaptions: liveCaptions,
                    meeting: meeting,
                    isLive: isLive && !controller.phase.isPaused,
                    unavailableReason: unavailableReason,
                    onToast: onToast
                )
            } else {
                summaryTabContent
            }
        }
        .padding(16)
        .animation(.easeOut(duration: 0.18), value: isCustom)
        .onAppear {
            if isLive {
                selectedTab = .ask
            }
        }
        .onChange(of: isLive) { _, live in
            if live {
                selectedTab = .ask
            }
        }
        .onChange(of: meeting.id) { _, _ in
            copiedRecently = false
            if isLive {
                selectedTab = .ask
            } else if meeting.summary != nil {
                selectedTab = .summary
            }
        }
    }

    @ViewBuilder
    private var summaryTabContent: some View {
        // Compact 2-column Template Selector
        TemplateSelectorGrid(selectedID: $templateID, customID: Self.customID)

        // Custom Prompt Input
        if isCustom {
            TextEditor(text: $customPrompt)
                .font(.callout)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 84, maxHeight: 150)
                .background(
                    Color(nsColor: .textBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 1),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(alignment: .topLeading) {
                    if customPrompt.isEmpty {
                        Text("Describe how the transcript should be summarized, e.g. \u{201C}List every customer objection and how it was answered.\u{201D}")
                            .font(.callout)
                            .foregroundStyle(.tertiary)
                            .padding(13)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
        }

        // Primary Generate Action
        Button {
            controller.summarize(
                meetingID: meeting.id,
                templateName: isCustom ? "Custom prompt" : template.name,
                systemPrompt: systemPrompt
            )
        } label: {
            ZStack {
                HStack(spacing: 7) {
                    if isRunningHere {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("Summarizing…")
                            .font(.callout.weight(.semibold))
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .semibold))
                        Text(generateButtonTitle)
                            .font(.callout.weight(.semibold))
                    }
                }

                if !isRunningHere {
                    HStack {
                        Spacer()
                        Text("⌘↩")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
        }
        .buttonStyle(.borderedProminent)
        .tint(AppTheme.brandAccent)
        .controlSize(.large)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!canGenerate)

        Rectangle()
            .fill(AppTheme.hairline(colorScheme))
            .frame(height: 1)

        // Summary Output Area
        ScrollView {
            result
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
        }
    }

    private var generateButtonTitle: String {
        if isLive {
            return meeting.summary == nil ? "Summarize So Far" : "Update Summary"
        }
        return meeting.summary == nil ? "Generate Summary" : "Regenerate"
    }

    @ViewBuilder
    private var result: some View {
        if isRunningHere {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(job.text.isEmpty ? "Reading transcript…" : "Writing summary…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if !job.text.isEmpty {
                    MarkdownText(text: job.text)
                }
            }
        } else if let error = job.error, job.meetingID == meeting.id {
            VStack(alignment: .leading, spacing: 8) {
                Label("Couldn't generate summary", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(colorScheme == .dark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.24), lineWidth: 1)
            )
        } else if let summary = meeting.summary {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Text(summary.templateName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.quaternary)
                    Text(summary.generatedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(AppTheme.cardFill(colorScheme), in: Capsule())

                if meeting.summaryPredatesEdits {
                    Label("Generated before the transcript was last edited. Regenerate to include the corrections.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                MarkdownText(text: summary.text)
            }
        } else if let reason = unavailableReason {
            VStack(alignment: .leading, spacing: 8) {
                Label("Apple Intelligence Required", systemImage: "apple.intelligence")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )
        } else if meeting.segments.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.alignleft")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text("Nothing to summarize yet")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("Once speech is transcribed, generate a structured recap right here.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .padding(.horizontal, 12)
        } else {
            VStack(spacing: 9) {
                Image(systemName: "sparkles")
                    .font(.title3)
                    .foregroundStyle(AppTheme.brandAccent.opacity(0.75))
                Text("Create a summary")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text("Choose a format and generate notes from this transcript on your Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .padding(.horizontal, 14)
            .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )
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

// MARK: - Inspector Mode Picker

private struct InspectorModePicker: View {
    @Binding var selectedTab: SummaryPanelView.InspectorTab
    let qaCount: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SummaryPanelView.InspectorTab.allCases, id: \.self) { tab in
                let active = (selectedTab == tab)
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                        Text(tab.label)
                            .font(.callout.weight(active ? .semibold : .medium))
                        if tab == .ask && qaCount > 0 {
                            Text("\(qaCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    active ? AppTheme.brandAccent.opacity(0.18) : Color.primary.opacity(0.08),
                                    in: Capsule()
                                )
                        }
                    }
                    .foregroundStyle(active ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(
                        active
                            ? Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.85 : 1)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(active ? AppTheme.hairline(colorScheme) : Color.clear, lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Live & Recorded Meeting Q&A View

private struct LiveMeetingQAView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var qaJob: QAJob
    @ObservedObject var liveCaptions: LiveCaptions
    let meeting: MeetingRecord
    let isLive: Bool
    let unavailableReason: String?
    var onToast: (String, String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var questionDraft = ""
    @State private var lastSubmittedQuestion = ""
    @State private var copiedEntryID: UUID?

    private static let bottomAnchor = "qa-bottom-anchor"

    private var isAskingHere: Bool { qaJob.isRunning && qaJob.meetingID == meeting.id }
    private var hasTranscriptContent: Bool {
        !meeting.segments.isEmpty || (isLive && !liveCaptions.items.isEmpty)
    }
    private var canAsk: Bool {
        !qaJob.isRunning && hasTranscriptContent && unavailableReason == nil
    }

    private var quickPrompts: [(title: String, icon: String, question: String)] {
        if isLive {
            return [
                ("Catch me up", "clock.arrow.circlepath", "Catch me up on what has been discussed so far, especially the last few minutes."),
                ("Action items so far", "checklist", "What action items, owners, or deadlines have come up so far?"),
                ("Decisions so far", "checkmark.seal", "What decisions have been made so far?"),
                ("Open questions", "questionmark.circle", "What open questions or unresolved points have come up so far?")
            ]
        } else {
            return [
                ("Key decisions", "checkmark.seal", "What were the key decisions made in this meeting?"),
                ("Action items & owners", "checklist", "List every action item, who owns it, and any deadline mentioned."),
                ("Open questions", "questionmark.circle", "What questions or issues were left unresolved?"),
                ("Main takeaways", "sparkles", "What are the top 3 takeaways from this meeting?")
            ]
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let reason = unavailableReason {
                            unavailableCard(reason)
                        } else if meeting.qaHistory.isEmpty && !isAskingHere && !(qaJob.error != nil && qaJob.meetingID == meeting.id) {
                            emptyState
                        } else {
                            ForEach(meeting.qaHistory) { entry in
                                qaEntryCard(entry)
                            }

                            if isAskingHere {
                                streamingCard
                            }

                            if let error = qaJob.error, qaJob.meetingID == meeting.id, !isAskingHere {
                                errorCard(error)
                            }
                        }

                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchor)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
                }
                .onChange(of: meeting.qaHistory.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                    }
                }
                .onChange(of: qaJob.answerText) { _, _ in
                    if isAskingHere {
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

            Rectangle()
                .fill(AppTheme.hairline(colorScheme))
                .frame(height: 1)

            composerBar
        }
        .onChange(of: meeting.id) { _, _ in
            copiedEntryID = nil
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !hasTranscriptContent {
            VStack(spacing: 8) {
                Image(systemName: isLive ? "waveform" : "bubble.left.and.text.bubble.right")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
                Text(isLive ? "Listening for speech…" : "Nothing to ask yet")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(isLive
                     ? "As soon as someone starts talking, ask questions about the live call right here."
                     : "Record or import a meeting to ask questions about its transcript.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .padding(.horizontal, 12)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(isLive ? "Ask about the live call" : "Ask about this meeting")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(isLive
                         ? "Query the transcript as it's being captured — answers run locally on your Mac."
                         : "Ask anything about what was said, who committed to what, or specific details.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 7) {
                    Text("TRY ASKING")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .tracking(0.5)

                    ForEach(quickPrompts, id: \.title) { prompt in
                        Button {
                            submit(prompt.question)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: prompt.icon)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(AppTheme.brandAccent)
                                    .frame(width: 16)
                                Text(prompt.title)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canAsk)
                    }
                }
            }
        }
    }

    private func qaEntryCard(_ entry: MeetingQAEntry) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 6) {
                Text(entry.question)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let timeLabel = entry.formattedTranscriptTime {
                    Text("@ \(timeLabel)")
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(
                AppTheme.brandAccent.opacity(colorScheme == .dark ? 0.16 : 0.09),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(AppTheme.brandAccent.opacity(0.22), lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 8) {
                MarkdownText(text: entry.answer)

                HStack {
                    Spacer()
                    Button {
                        copyAnswer(entry)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedEntryID == entry.id ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10, weight: .medium))
                            Text(copiedEntryID == entry.id ? "Copied" : "Copy")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(copiedEntryID == entry.id ? .green : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(AppTheme.cardFill(colorScheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Copy answer")
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private var streamingCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(qaJob.question)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    AppTheme.brandAccent.opacity(colorScheme == .dark ? 0.16 : 0.09),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(AppTheme.brandAccent.opacity(0.22), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(qaJob.answerText.isEmpty
                         ? (isLive ? "Checking live transcript…" : "Checking transcript…")
                         : "Answering…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if !qaJob.answerText.isEmpty {
                    MarkdownText(text: qaJob.answerText)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Couldn't answer question", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if !lastSubmittedQuestion.isEmpty {
                    Button("Retry") {
                        submit(lastSubmittedQuestion)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!canAsk)
                }
                Button("Dismiss") {
                    qaJob.dismissError()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.12 : 0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.24), lineWidth: 1)
        )
    }

    private func unavailableCard(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Apple Intelligence Required", systemImage: "apple.intelligence")
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineSpacing(2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }

    private var composerBar: some View {
        let trimmed = questionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendDisabled = trimmed.isEmpty || !canAsk

        return HStack(spacing: 8) {
            TextField(
                isLive ? "Ask about the live call…" : "Ask about this meeting…",
                text: $questionDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.callout)
            .lineLimit(1...4)
            .disabled(!canAsk)
            .onSubmit {
                submit(questionDraft)
            }

            Button {
                submit(questionDraft)
            } label: {
                Image(systemName: isAskingHere ? "ellipsis" : "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(
                        sendDisabled ? Color.secondary.opacity(0.35) : AppTheme.brandAccent,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(sendDisabled)
            .help("Ask question (Return)")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            Color(nsColor: .textBackgroundColor).opacity(colorScheme == .dark ? 0.65 : 1),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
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
                if copiedEntryID == entryID {
                    copiedEntryID = nil
                }
            }
        }
    }
}

// MARK: - Template Selector Grid

private struct TemplateSelectorGrid: View {
    @Binding var selectedID: String
    let customID: String

    private struct TemplateOption: Identifiable {
        let id: String
        let shortTitle: String
        let icon: String
    }

    private var options: [TemplateOption] {
        var list = SummaryTemplate.all.map { tmpl in
            TemplateOption(id: tmpl.id, shortTitle: Self.shortLabel(for: tmpl), icon: Self.icon(for: tmpl.id))
        }
        list.append(TemplateOption(id: customID, shortTitle: "Custom", icon: "slider.horizontal.3"))
        return list
    }

    private let columns = [
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7)
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 7) {
            ForEach(options) { option in
                TemplateChip(
                    title: option.shortTitle,
                    icon: option.icon,
                    isSelected: selectedID == option.id
                ) {
                    selectedID = option.id
                }
            }
        }
    }

    private static func shortLabel(for template: SummaryTemplate) -> String {
        switch template.id {
        case "notes": return "Meeting notes"
        case "actions": return "Action items"
        case "brief": return "Exec brief"
        case "minutes": return "Minutes"
        case "email": return "Follow-up"
        default: return template.name
        }
    }

    private static func icon(for id: String) -> String {
        switch id {
        case "notes": return "doc.text"
        case "actions": return "checklist"
        case "brief": return "bolt.horizontal"
        case "minutes": return "list.bullet.rectangle"
        case "email": return "envelope"
        default: return "sparkles"
        }
    }
}

private struct TemplateChip: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AppTheme.brandAccent : .secondary)
                    .frame(width: 14)

                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
    }

    private var backgroundColor: Color {
        if isSelected {
            return AppTheme.brandAccent.opacity(colorScheme == .dark ? 0.18 : 0.10)
        }
        return isHovered ? AppTheme.hoverFill(colorScheme) : AppTheme.cardFill(colorScheme)
    }

    private var borderColor: Color {
        if isSelected {
            return AppTheme.brandAccent.opacity(colorScheme == .dark ? 0.55 : 0.42)
        }
        return AppTheme.hairline(colorScheme)
    }
}

// MARK: - Rich Markdown Renderer

/// Renders the Markdown the model produces: headings, checkboxes, bullet/numbered lists, quotes, rules, and inline styles.
struct MarkdownText: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                lineView(line, isFirst: idx == 0)
            }
        }
        .font(.system(size: 13.5))
        .lineSpacing(4)
        .foregroundStyle(.primary.opacity(0.92))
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
                .fill(AppTheme.hairline(colorScheme))
                .frame(height: 1)
                .padding(.vertical, 4)
        } else if line.hasPrefix("#") {
            let level = line.prefix { $0 == "#" }.count
            let heading = String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            Text(inline(heading))
                .font(headingFont(for: level))
                .foregroundStyle(.primary)
                .padding(.top, isFirst ? 0 : (level <= 2 ? 10 : 6))
                .padding(.bottom, 1)
        } else if line.hasPrefix("> ") {
            let quote = String(line.dropFirst(2))
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(AppTheme.brandAccent.opacity(0.45))
                    .frame(width: 2.5)
                Text(inline(quote))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        } else if let checkbox = checkboxMarker(line) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: checkbox.checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 12))
                    .foregroundStyle(checkbox.checked ? Color.green : AppTheme.brandAccent.opacity(0.75))
                Text(inline(checkbox.rest))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
        } else if let marker = listMarker(line) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker.symbol)
                    .font(.system(size: marker.isNumbered ? 12.5 : 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(marker.isNumbered ? AnyShapeStyle(.secondary) : AnyShapeStyle(AppTheme.brandAccent.opacity(0.75)))
                Text(inline(marker.rest))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
        } else {
            Text(inline(line))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return .system(size: 16, weight: .bold)
        case 2: return .system(size: 14, weight: .semibold)
        default: return .system(size: 13.5, weight: .semibold)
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
