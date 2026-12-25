import AppKit
import SwiftUI

struct LiveSummaryView: View {
    let controller: MeetingController
    let meeting: MeetingRecord
    let isLive: Bool
    let onJump: (UUID) -> Void
    let onCopy: () -> Void
    var statusBanner: AnyView? = nil
    @Environment(\.undoManager) private var undoManager
    /// Remembered across meetings. Empty means the automatic overview.
    @AppStorage("summaryTemplate") private var templateID = ""

    private var template: SummaryTemplate? { SummaryTemplate.all.first { $0.id == templateID } }

    var body: some View {
        let template = template
        let report = template.flatMap { meeting.segments.isEmpty ? nil : meeting.report($0) }
        let pending = meeting.segments.filter(\.needsReview)
        let sources = Dictionary(meeting.segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        VStack(spacing: 0) {
            statusBar(template: template, report: report, through: meeting.topicSummary?.lastID.flatMap { sources[$0] })
            if let statusBanner {
                statusBanner
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let template, let report {
                        sectionHeader(template.name.uppercased())
                        MarkdownText(text: report.text, citations: report.citations, onJump: onJump)
                    } else if let summary = meeting.topicSummary, !summary.topics.isEmpty {
                        overview(summary)
                        if meeting.untranslatedNonEnglishSegmentCount > 0 {
                            untranslatedNotice(count: meeting.untranslatedNonEnglishSegmentCount)
                        }
                        sectionHeader("MAIN TOPICS AND KEY POINTS")
                        ForEach(Array(summary.topics.enumerated()), id: \.element.id) { index, topic in
                            topicSection(topic, number: index + 1, sources: sources)
                        }
                    } else {
                        if meeting.untranslatedNonEnglishSegmentCount > 0 {
                            untranslatedNotice(count: meeting.untranslatedNonEnglishSegmentCount)
                        }
                        emptyState
                    }
                    if report == nil, !meeting.userNotes.isEmpty { ownNotes }
                    if !pending.isEmpty { reviewQueue(pending) }
                    if let saved = meeting.summary, !saved.text.isEmpty {
                        DisclosureGroup {
                            if meeting.summaryPredatesEdits {
                                Text("The transcript has changed since this summary was saved.")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.ledAmber)
                            }
                            MarkdownText(text: saved.text, citations: saved.citations ?? [], onJump: onJump)
                                .padding(.top, 8)
                        } label: { heading("Previously saved summary") }
                    }
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(AppTheme.ink)
        .background(AppTheme.surfacePrimary)
    }

    private var status: String {
        guard isLive else { return "SUMMARY" }
        if controller.phase.isPaused { return "PAUSED" }
        if controller.phase == .finalizing { return "FINISHING…" }
        return "UPDATES EVERY 5S"
    }

    private var ownNotes: some View {
        var notes = NotesReport()
        for note in meeting.userNotes { notes.append(note: note) }
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader("MY NOTES")
            MarkdownText(text: notes.text, citations: notes.citations, onJump: onJump)
        }
    }

    private var templateMenu: some View {
        Menu {
            Picker("Summary Template", selection: $templateID) {
                Text("Automatic overview").tag("")
                ForEach(SummaryTemplate.all) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Text((template?.shortName ?? "Overview").uppercased())
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.5)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: 22)
        }
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose a summary template")
        .accessibilityLabel("Summary template: \(template?.name ?? "Automatic overview")")
    }

    private func statusBar(template: SummaryTemplate?, report: NotesReport?, through source: TranscriptSegment?) -> some View {
        DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
            HardwareLED(
                color: isLive ? (controller.phase.isPaused ? AppTheme.ledAmber : AppTheme.ledMint) : AppTheme.signalOrange,
                isOn: true,
                size: 5,
                pulsing: isLive && !controller.phase.isPaused
            )
            Text(status)
                .font(AppTheme.monoLabel(9, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(AppTheme.inkSecondary)
            if report != nil {
                sourceBadge(.local)
            } else if let summary = meeting.topicSummary, !summary.topics.isEmpty, let summarySource = summary.source {
                sourceBadge(summarySource)
            }
            if report == nil, let source {
                Button { onJump(source.id) } label: {
                    WinampTelemetryBadge(text: "THROUGH \(source.formattedEndTime)", tint: AppTheme.ledBlue)
                }
                .buttonStyle(.plain)
                .help("Go to the last sentence reviewed for this summary")
            }
            Spacer(minLength: 0)
            templateMenu
            if let text = copyText(template: template, report: report) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(MarkdownExport.inert(text), forType: .string)
                    onCopy()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("COPY")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .tracking(0.5)
                    }
                    .foregroundStyle(AppTheme.ink)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                .help(template?.id == "email" ? "Copy the email" : "Copy summary with timestamps")
            }
        }
    }

    private func copyText(template: SummaryTemplate?, report: NotesReport?) -> String? {
        if let template, let report { return template.copyText(report) }
        guard let summary = meeting.topicSummary, !summary.topics.isEmpty else { return nil }
        return summary.report(in: meeting).text
    }

    @ViewBuilder
    private func sourceBadge(_ source: RecordingSummary.Source) -> some View {
        switch source {
        case .appleIntelligence:
            WinampTelemetryBadge(text: "★ APPLE INTELLIGENCE", tint: AppTheme.ledViolet)
                .help("Organized on-device by Apple Intelligence using confirmed transcript evidence")
        case .local:
            WinampTelemetryBadge(text: "LOCAL NOTES", tint: AppTheme.ledMint)
                .help("Built locally from transcript rules without Apple Intelligence")
        }
    }

    private func untranslatedNotice(count: Int) -> some View {
        let langName = meeting.languageIdentifier.map { SupportedSpeechLanguage.shortDisplayName(for: $0) } ?? "non-English"
        let noun = count == 1 ? "line was" : "lines were"
        return HStack(alignment: .top, spacing: 8) {
            HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                .padding(.top, 4)
            Text("\(count) untranslated \(langName) \(noun) not analyzed by English decision and action-item rules. Translate the transcript to English for full extraction.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ledAmber.opacity(0.09), in: RoundedRectangle(cornerRadius: 3.5))
        .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(AppTheme.ledAmber.opacity(0.32), lineWidth: 1))
    }

    private func overview(_ summary: RecordingSummary) -> some View {
        RecessedOLEDWell(cornerRadius: 3.5) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5)
                    Text("FOCUS")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(1.0)
                        .foregroundStyle(AppTheme.signalOrange)
                    Spacer()
                    WinampTelemetryBadge(
                        text: "\(summary.topics.count) \(summary.topics.count == 1 ? "TOPIC" : "TOPICS")",
                        tint: AppTheme.oledGreen
                    )
                }

                Text(summary.focus)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(AppTheme.oledInk)
                    .fixedSize(horizontal: false, vertical: true)

                Rectangle()
                    .fill(AppTheme.oledBorderLight.opacity(0.3))
                    .frame(height: 1)
                    .padding(.vertical, 2)

                Text("PURPOSE")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(1.0)
                    .foregroundStyle(AppTheme.oledDim)

                Text(summary.purpose ?? "The purpose isn’t clear from the transcript yet.")
                    .foregroundStyle(summary.purpose == nil ? AppTheme.oledDim : AppTheme.oledInk.opacity(0.9))
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .textSelection(.enabled)
            .lineSpacing(2)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .font(AppTheme.monoLabel(9, weight: .bold))
                .tracking(1.0)
                .foregroundStyle(AppTheme.inkSecondary)
                .accessibilityAddTraits(.isHeader)
            EtchedSeam(axis: .horizontal)
        }
    }

    private func topicSection(_ topic: RecordingSummary.Topic, number: Int,
                              sources: [UUID: TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%02d", number))
                    .font(AppTheme.monoLabel(10, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .recessedWell(cornerRadius: 2.5, accentBorder: AppTheme.signalOrange.opacity(0.4), fill: AppTheme.oledTop)

                Text(topic.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
            }
            ForEach(topic.points) { point in
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(AppTheme.signalOrange.opacity(0.85))
                        .frame(width: 4.5, height: 4.5)
                        .padding(.top, 6)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(point.text)
                            .font(.system(size: 13))
                            .foregroundStyle(AppTheme.ink.opacity(0.92))
                            .lineSpacing(2.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        if !point.sources.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)], alignment: .leading, spacing: 5) {
                                ForEach(point.sources, id: \.self) { id in
                                    if let segment = sources[id] { sourceButton(segment) }
                                }
                            }
                        }
                    }
                }
            }
            EtchedSeam(axis: .horizontal)
                .padding(.top, 4)
        }
    }

    private var emptyState: some View {
        let title: String
        let message: String
        if meeting.segments.isEmpty {
            title = isLive ? "WAITING FOR SPEECH" : "NO TRANSCRIPT"
            message = "The focus, purpose and key points will appear as speech is transcribed."
        } else if meeting.topicSummary == nil {
            title = "READING TRANSCRIPT…"
            message = "Organizing topics and key points on-device."
        } else {
            title = "NO CLEAR TOPICS YET"
            message = "The summary uses finalized sentences with confirmed wording."
        }
        return HardwareEmptyWell(
            title: title,
            message: message,
            ledColor: isLive ? AppTheme.ledMint : AppTheme.inkTertiary,
            ledOn: isLive
        )
    }

    private func reviewQueue(_ pending: [TranscriptSegment]) -> some View {
        DisclosureGroup {
            Text("These sentences stay out of the summary until you confirm or correct them.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)
            ForEach(pending.reversed()) { segment in
                VStack(alignment: .leading, spacing: 7) {
                    sourceButton(segment)
                    Text(segment.text)
                        .foregroundStyle(AppTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let alternate = segment.alternativeText {
                        heading("Second pass")
                        Text(alternate)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { reviewActions(segment) }
                        VStack(alignment: .leading, spacing: 6) { reviewActions(segment) }
                    }
                }
                .font(.system(size: 12))
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .recessedWell(cornerRadius: 3.5)
                .padding(.bottom, 5)
            }
        } label: {
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                Text("CHECK WORDS · \(pending.count)")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.7)
            }
            .foregroundStyle(AppTheme.ledAmber)
        }
    }

    @ViewBuilder private func reviewActions(_ segment: TranscriptSegment) -> some View {
        Button {
            controller.acceptTranscript(meetingID: meeting.id, segmentID: segment.id)
        } label: {
            Text("KEEP ORIGINAL")
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .foregroundStyle(AppTheme.ink)
                .padding(.horizontal, 8)
                .frame(height: 23)
        }
        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))

        if let alternate = segment.alternativeText {
            Button {
                controller.correctTranscript(meetingID: meeting.id, segmentID: segment.id,
                                             replacing: segment.text, with: alternate, undoManager: undoManager)
            } label: {
                Text("USE SECOND PASS")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(height: 23)
            }
            .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased())
            .font(AppTheme.monoLabel(9, weight: .bold))
            .tracking(0.8)
            .foregroundStyle(AppTheme.inkSecondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func sourceButton(_ segment: TranscriptSegment) -> some View {
        let speaker = meeting.speaker(for: segment.speakerId)
        return TranscriptJumpChip(
            time: segment.formattedTime,
            speakerLabel: speaker?.label ?? "Unidentified",
            speakerColor: speaker?.color,
            needsReview: segment.needsReview,
            action: { onJump(segment.id) }
        )
        .help(segment.needsReview ? "Check recognition at this sentence" : "Show this sentence in the transcript")
    }
}
