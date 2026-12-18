import AppKit
import SwiftUI

/// Right-hand on-device Co-Processor inspector: live & recorded Q&A ("QUERY") plus 6-pad templated/custom summaries ("DIGEST").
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
            case .ask: return "QUERY"
            case .summary: return "DIGEST"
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
        VStack(alignment: .leading, spacing: 11) {
            // Co-Processor Header
            HStack(spacing: 7) {
                HardwareLED(
                    color: isLive && controller.phase.isPaused ? AppTheme.ledAmber : AppTheme.signalOrange,
                    isOn: true,
                    size: 5.5,
                    pulsing: isLive && !controller.phase.isPaused
                )

                Text("CO-PROC")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .tracking(1.1)
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .accessibilityAddTraits(.isHeader)

                if isLive && controller.phase.isPaused {
                    statusChip("PAUSE", color: AppTheme.ledAmber)
                } else if isLive {
                    statusChip("LIVE", color: AppTheme.signalOrange)
                } else {
                    Text("LOCAL ML")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 2.5))
                        .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 0.75))
                }

                Spacer()

                if selectedTab == .summary, let summary = meeting.summary, !isRunningHere {
                    Button {
                        copySummary(summary.text)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedRecently ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 9.5, weight: .bold))
                            Text(copiedRecently ? "COPIED" : "COPY")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                        }
                        .foregroundStyle(copiedRecently ? AppTheme.encoderMint : AppTheme.inkSecondary(colorScheme))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
                    .help("Copy summary text")
                } else if selectedTab == .ask, !meeting.qaHistory.isEmpty, !isAskingHere {
                    Button {
                        controller.clearQAHistory(meetingID: meeting.id)
                    } label: {
                        Text("CLEAR")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
                    .help("Clear Q&A history for this meeting")
                }
            }

            // Mechanical Mode Switcher (QUERY | DIGEST)
            HardwareRockerSwitch(
                selection: $selectedTab,
                options: [
                    .init(value: .ask, label: "QUERY", badge: meeting.qaHistory.isEmpty ? nil : "\(meeting.qaHistory.count)"),
                    .init(value: .summary, label: "DIGEST")
                ]
            )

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
        .padding(13)
        .background(AppTheme.chassisAlt(colorScheme))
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

    private func statusChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(AppTheme.monoLabel(8.5, weight: .bold))
            .tracking(0.7)
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 2.5))
            .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(color.opacity(0.45), lineWidth: 0.75))
    }

    @ViewBuilder
    private var summaryTabContent: some View {
        // EP-133 6-Pad Template Matrix
        TemplateSelectorGrid(selectedID: $templateID, customID: Self.customID)

        // Custom Prompt Input Well
        if isCustom {
            TextEditor(text: $customPrompt)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 78, maxHeight: 138)
                .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(alignment: .topLeading) {
                    if customPrompt.isEmpty {
                        Text("Describe how the tape should be digested, e.g. “List every technical risk and owner.”")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                            .padding(12)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
        }

        // Primary Signal-Orange Hardware Trigger Bar
        Button {
            controller.summarize(
                meetingID: meeting.id,
                templateName: isCustom ? "Custom prompt" : template.name,
                systemPrompt: systemPrompt
            )
        } label: {
            HStack(spacing: 7) {
                if isRunningHere {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("PROCESSING DIGEST…")
                        .font(AppTheme.monoLabel(10, weight: .bold))
                        .tracking(0.7)
                } else {
                    Text(generateButtonTitle)
                        .font(AppTheme.monoLabel(10.5, weight: .bold))
                        .tracking(0.8)
                }

                Spacer()

                if !isRunningHere {
                    Text("⌘↩")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 2.5))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!canGenerate)
        .opacity(canGenerate ? 1.0 : 0.45)

        // Recessed Digest Readout Well
        ScrollView {
            result
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 12)
        }
    }

    private var generateButtonTitle: String {
        if isLive {
            return meeting.summary == nil ? "DIGEST SO FAR" : "UPDATE DIGEST"
        }
        return meeting.summary == nil ? "RUN DIGEST" : "RE-RUN DIGEST"
    }

    @ViewBuilder
    private var result: some View {
        if isRunningHere {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                    Text(job.text.isEmpty ? "READING TAPE…" : "WRITING DIGEST…")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(AppTheme.signalOrange)
                }
                if !job.text.isEmpty {
                    MarkdownText(text: job.text)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(AppTheme.signalOrange.opacity(0.45), lineWidth: 1))
        } else if let error = job.error, job.meetingID == meeting.id {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                    Text("CO-PROC ERROR")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                }
                Text(error)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .textSelection(.enabled)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.ledAmber.opacity(colorScheme == .dark ? 0.12 : 0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.ledAmber.opacity(0.38), lineWidth: 1)
            )
        } else if let summary = meeting.summary {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(summary.templateName.uppercased())
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(AppTheme.ink(colorScheme))
                    Spacer()
                    Text(summary.generatedAt.formatted(date: .abbreviated, time: .shortened).uppercased())
                        .font(AppTheme.monoLabel(8.5, weight: .medium))
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                }
                .padding(.bottom, 7)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AppTheme.hairline(colorScheme)).frame(height: 1)
                }

                if meeting.summaryPredatesEdits {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                        Text("TAPE MODIFIED · RE-RUN TO INCLUDE EDITS")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.ledAmber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.ledAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                }

                MarkdownText(text: summary.text)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )
        } else if let reason = unavailableReason {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.inkTertiary(colorScheme), isOn: false, size: 5.5)
                    Text("ON-DEVICE ML OFFLINE")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(AppTheme.ink(colorScheme))
                }
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .lineSpacing(2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )
        } else if meeting.segments.isEmpty {
            VStack(spacing: 6) {
                Text("BUFFER EMPTY")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.9)
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                Text("Once speech is transcribed, press RUN DIGEST to generate structured notes.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .padding(.horizontal, 12)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1))
        } else {
            VStack(spacing: 7) {
                Text("READY TO DIGEST")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.9)
                    .foregroundStyle(AppTheme.ink(colorScheme))
                Text("Select a pad (01–06) above and press RUN DIGEST (⌘↩) to process locally.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .padding(.horizontal, 12)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )
        }
    }

    private func copySummary(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MarkdownExport.inert(text), forType: .string)
        onToast("doc.on.doc", "Copied digest")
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

// MARK: - Live & Recorded Meeting Query Terminal (Ask)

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

    private var quickPrompts: [(fnKey: String, title: String, question: String)] {
        if isLive {
            return [
                ("F1", "CATCH UP", "Catch me up on what has been discussed so far, especially the last few minutes."),
                ("F2", "ACTIONS", "What action items, owners, or deadlines have come up so far?"),
                ("F3", "DECISIONS", "What decisions have been made so far?"),
                ("F4", "OPEN ?", "What open questions or unresolved points have come up so far?")
            ]
        } else {
            return [
                ("F1", "DECISIONS", "What were the key decisions made in this meeting?"),
                ("F2", "ACTIONS", "List every action item, who owns it, and any deadline mentioned."),
                ("F3", "OPEN ?", "What questions or issues were left unresolved?"),
                ("F4", "TAKEAWAYS", "What are the top 3 takeaways from this meeting?")
            ]
        }
    }

    private let fnColumns = [
        GridItem(.flexible(), spacing: 5),
        GridItem(.flexible(), spacing: 5)
    ]

    var body: some View {
        VStack(spacing: 9) {
            // F1–F4 Quick-Trigger Function Keys (always handy when transcript exists)
            if hasTranscriptContent && unavailableReason == nil {
                LazyVGrid(columns: fnColumns, spacing: 5) {
                    ForEach(quickPrompts, id: \.fnKey) { prompt in
                        Button {
                            submit(prompt.question)
                        } label: {
                            HStack(spacing: 5) {
                                Text(prompt.fnKey)
                                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                                    .foregroundStyle(AppTheme.signalOrange)
                                Text(prompt.title)
                                    .font(AppTheme.monoLabel(9, weight: .bold))
                                    .tracking(0.4)
                                    .foregroundStyle(AppTheme.ink(colorScheme))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3.5))
                        .disabled(!canAsk)
                    }
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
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
                    .padding(.bottom, 6)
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
            VStack(spacing: 6) {
                Text(isLive ? "LISTENING FOR SPEECH…" : "TAPE BUFFER EMPTY")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                Text(isLive
                     ? "As soon as speech starts, query the live call locally right here."
                     : "Record or import a meeting to query its transcript.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 26)
            .padding(.horizontal, 12)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1))
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text(isLive ? "LIVE TAPE QUERY READY" : "ARCHIVE QUERY READY")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.ink(colorScheme))
                Text(isLive
                     ? "Tap F1–F4 or type a question below — answers stream locally from live captions + log."
                     : "Tap F1–F4 or type a question below to inspect decisions, owners, or exact quotes.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .lineSpacing(2)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )
        }
    }

    private func qaEntryCard(_ entry: MeetingQAEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 6) {
                Text(entry.question)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let timeLabel = entry.formattedTranscriptTime {
                    Text("@\(timeLabel)")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(AppTheme.selectedChipFill(colorScheme), in: RoundedRectangle(cornerRadius: 2.5))
                        .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(AppTheme.signalOrange.opacity(0.4), lineWidth: 0.75))
                }
            }
            .padding(.bottom, 5)
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppTheme.hairline(colorScheme)).frame(height: 1)
            }

            MarkdownText(text: entry.answer)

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
                    .foregroundStyle(copiedEntryID == entry.id ? AppTheme.encoderMint : AppTheme.inkSecondary(colorScheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
                .help("Copy answer")
            }
        }
        .padding(10)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }

    private var streamingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(qaJob.question)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(AppTheme.ink(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 5)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AppTheme.hairline(colorScheme)).frame(height: 1)
                }

            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                Text(qaJob.answerText.isEmpty
                     ? (isLive ? "SCANNING LIVE TAPE…" : "SCANNING TAPE…")
                     : "STREAMING ANSWER…")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(AppTheme.signalOrange)
            }
            if !qaJob.answerText.isEmpty {
                MarkdownText(text: qaJob.answerText)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.signalOrange.opacity(0.45), lineWidth: 1)
        )
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                Text("QUERY FAILED")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.ledAmber)
            }
            Text(message)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if !lastSubmittedQuestion.isEmpty {
                    Button {
                        submit(lastSubmittedQuestion)
                    } label: {
                        Text("RETRY")
                            .font(AppTheme.monoLabel(9, weight: .bold))
                            .foregroundStyle(AppTheme.ink(colorScheme))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
                    .disabled(!canAsk)
                }
                Button {
                    qaJob.dismissError()
                } label: {
                    Text("DISMISS")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ledAmber.opacity(colorScheme == .dark ? 0.12 : 0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.ledAmber.opacity(0.38), lineWidth: 1)
        )
    }

    private func unavailableCard(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("ON-DEVICE ML OFFLINE")
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .foregroundStyle(AppTheme.ink(colorScheme))
            Text(reason)
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                .lineSpacing(2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }

    private var composerBar: some View {
        let trimmed = questionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendDisabled = trimmed.isEmpty || !canAsk

        return HStack(spacing: 6) {
            TextField(
                isLive ? "ASK LIVE TAPE…" : "ASK TAPE…",
                text: $questionDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(AppTheme.monoLabel(11, weight: .medium))
            .foregroundStyle(AppTheme.ink(colorScheme))
            .lineLimit(1...4)
            .disabled(!canAsk)
            .onSubmit {
                submit(questionDraft)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
            )

            Button {
                submit(questionDraft)
            } label: {
                Image(systemName: isAskingHere ? "ellipsis" : "return")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 4))
            .disabled(sendDisabled)
            .opacity(sendDisabled ? 0.42 : 1.0)
            .help("Ask question (Return)")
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
                if copiedEntryID == entryID {
                    copiedEntryID = nil
                }
            }
        }
    }
}

// MARK: - EP-133 6-Pad Template Selector Matrix

private struct TemplateSelectorGrid: View {
    @Binding var selectedID: String
    let customID: String

    private struct TemplateOption: Identifiable {
        let id: String
        let index: String
        let shortTitle: String
    }

    private var options: [TemplateOption] {
        var list = SummaryTemplate.all.enumerated().map { idx, tmpl in
            TemplateOption(
                id: tmpl.id,
                index: String(format: "%02d", idx + 1),
                shortTitle: Self.shortLabel(for: tmpl)
            )
        }
        list.append(TemplateOption(
            id: customID,
            index: String(format: "%02d", list.count + 1),
            shortTitle: "CUSTOM"
        ))
        return list
    }

    private let columns = [
        GridItem(.flexible(), spacing: 6),
        GridItem(.flexible(), spacing: 6)
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(options) { option in
                TemplatePad(
                    index: option.index,
                    title: option.shortTitle,
                    isSelected: selectedID == option.id
                ) {
                    selectedID = option.id
                }
            }
        }
    }

    private static func shortLabel(for template: SummaryTemplate) -> String {
        switch template.id {
        case "notes": return "NOTES"
        case "actions": return "ACTIONS"
        case "brief": return "BRIEF"
        case "minutes": return "MINUTES"
        case "email": return "EMAIL"
        default: return template.name.uppercased()
        }
    }
}

private struct TemplatePad: View {
    let index: String
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(index)
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(isSelected ? AppTheme.signalOrange : AppTheme.inkTertiary(colorScheme))
                    Spacer()
                    HardwareLED(color: AppTheme.signalOrange, isOn: isSelected, size: 5)
                }

                Text(title)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isSelected ? .active : .standard, cornerRadius: 4))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Rich Markdown Renderer (TE Typographic Hierarchy)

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
        .font(.system(size: 12.5))
        .lineSpacing(3.5)
        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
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
            Text(inline(heading.uppercased()))
                .font(headingFont(for: level))
                .tracking(0.8)
                .foregroundStyle(level <= 2 ? AppTheme.signalOrange : AppTheme.ink(colorScheme))
                .padding(.top, isFirst ? 0 : (level <= 2 ? 8 : 5))
                .padding(.bottom, 1)
        } else if line.hasPrefix("> ") {
            let quote = String(line.dropFirst(2))
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(AppTheme.signalOrange)
                    .frame(width: 2)
                Text(inline(quote))
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        } else if let checkbox = checkboxMarker(line) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: checkbox.checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(checkbox.checked ? AppTheme.encoderMint : AppTheme.signalOrange)
                Text(inline(checkbox.rest))
                    .foregroundStyle(AppTheme.ink(colorScheme).opacity(0.9))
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
                        .padding(.top, 6)
                }
                Text(inline(marker.rest))
                    .foregroundStyle(AppTheme.ink(colorScheme).opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
        } else {
            Text(inline(line))
                .foregroundStyle(AppTheme.ink(colorScheme).opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: return AppTheme.monoLabel(11, weight: .bold)
        case 2: return AppTheme.monoLabel(10, weight: .bold)
        default: return AppTheme.monoLabel(9.5, weight: .bold)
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
