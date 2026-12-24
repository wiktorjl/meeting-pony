import AppKit
import SwiftUI

struct LiveSummaryView: View {
    let controller: MeetingController
    let meeting: MeetingRecord
    let isLive: Bool
    let onJump: (UUID) -> Void
    let onCopy: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let pending = meeting.segments.filter(\.needsReview)
        let sources = Dictionary(meeting.segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        VStack(spacing: 0) {
            statusBar(through: meeting.topicSummary?.lastID.flatMap { sources[$0] })
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let summary = meeting.topicSummary, !summary.topics.isEmpty {
                        overview(summary)
                        if meeting.untranslatedNonEnglishSegmentCount > 0 {
                            untranslatedNotice(count: meeting.untranslatedNonEnglishSegmentCount)
                        }
                        heading("Main topics and key points")
                        ForEach(Array(summary.topics.enumerated()), id: \.element.id) { index, topic in
                            topicSection(topic, number: index + 1, sources: sources)
                        }
                    } else {
                        if meeting.untranslatedNonEnglishSegmentCount > 0 {
                            untranslatedNotice(count: meeting.untranslatedNonEnglishSegmentCount)
                        }
                        emptyState
                    }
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
                .padding(16)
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

    private func statusBar(through source: TranscriptSegment?) -> some View {
        HStack(spacing: 7) {
            if isLive {
                HardwareLED(color: controller.phase.isPaused ? AppTheme.ledAmber : AppTheme.ledMint,
                            isOn: true, size: 5)
            }
            Text(status)
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .foregroundStyle(AppTheme.inkSecondary)
            if let summary = meeting.topicSummary, !summary.topics.isEmpty, let summarySource = summary.source {
                sourceBadge(summarySource)
            }
            if let source {
                Button { onJump(source.id) } label: {
                    Text("THROUGH \(source.formattedEndTime)")
                        .font(AppTheme.monoLabel(9, weight: .medium))
                        .foregroundStyle(AppTheme.ledBlue)
                }
                .buttonStyle(.plain)
                .help("Go to the last sentence reviewed for this summary")
            }
            Spacer(minLength: 0)
            if let summary = meeting.topicSummary, !summary.topics.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(MarkdownExport.inert(summary.report(in: meeting).text), forType: .string)
                    onCopy()
                } label: {
                    Label("COPY", systemImage: "doc.on.doc")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .padding(.horizontal, 8)
                        .frame(height: 23)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .help("Copy summary with timestamps")
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 39)
        .background(Color(hex: "#1A1D24"))
        .overlay(alignment: .bottom) { Rectangle().fill(AppTheme.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private func sourceBadge(_ source: RecordingSummary.Source) -> some View {
        switch source {
        case .appleIntelligence:
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.system(size: 8.5, weight: .bold))
                Text("APPLE INTELLIGENCE")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
            }
            .foregroundStyle(AppTheme.ledViolet)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(AppTheme.ledViolet.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(AppTheme.ledViolet.opacity(0.35), lineWidth: 1))
            .help("Organized on-device by Apple Intelligence using confirmed transcript evidence")
        case .local:
            Text("LOCAL NOTES")
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .foregroundStyle(AppTheme.inkSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(AppTheme.hairline.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(AppTheme.wellBorderLight.opacity(0.45), lineWidth: 1))
                .help("Built locally from transcript rules without Apple Intelligence")
        }
    }

    private func untranslatedNotice(count: Int) -> some View {
        let langName = meeting.languageIdentifier.map { SupportedSpeechLanguage.shortDisplayName(for: $0) } ?? "non-English"
        let noun = count == 1 ? "line was" : "lines were"
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "globe")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AppTheme.ledAmber)
                .padding(.top, 1)
            Text("\(count) untranslated \(langName) \(noun) not analyzed by English decision and action-item rules. Translate the transcript to English for full extraction.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ledAmber.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(AppTheme.ledAmber.opacity(0.30), lineWidth: 1))
    }

    private func overview(_ summary: RecordingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            heading("Focus")
            Text(summary.focus)
                .font(.system(size: 17, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            heading("Purpose").padding(.top, 5)
            Text(summary.purpose ?? "The purpose isn’t clear from the transcript yet.")
                .foregroundStyle(summary.purpose == nil ? AppTheme.inkSecondary : AppTheme.ink)
                .font(.system(size: 13.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .textSelection(.enabled)
        .lineSpacing(2)
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .recessedWell(cornerRadius: 5)
    }

    private func topicSection(_ topic: RecordingSummary.Topic, number: Int,
                              sources: [UUID: TranscriptSegment]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(String(format: "%02d", number))
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                Text(topic.title)
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
            }
            ForEach(topic.points) { point in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("•").foregroundStyle(AppTheme.inkSecondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(point.text)
                            .font(.system(size: 13))
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), alignment: .leading)], alignment: .leading) {
                            ForEach(point.sources, id: \.self) { id in
                                if let segment = sources[id] { sourceButton(segment) }
                            }
                        }
                    }
                }
            }
            Rectangle().fill(AppTheme.hairline).frame(height: 1).padding(.top, 3)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 7) {
            if meeting.segments.isEmpty {
                heading(isLive ? "Waiting for speech" : "No transcript")
                Text("The focus, purpose and key points will appear as speech is transcribed.")
            } else if meeting.topicSummary == nil {
                heading("Reading transcript…")
            } else {
                heading("No clear topics yet")
                Text("The summary uses finalized sentences with confirmed wording.")
            }
        }
        .font(.callout)
        .foregroundStyle(AppTheme.inkSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func reviewQueue(_ pending: [TranscriptSegment]) -> some View {
        DisclosureGroup {
            Text("These sentences stay out of the summary until you confirm or correct them.")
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
