import AppKit
import SwiftUI

/// Ask with every meeting as the source. Each answer names the meetings its quotes came from.
struct ArchiveAskView<ScopeSwitch: View>: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var job: ArchiveQAJob
    let unavailableReason: String?
    let scopeSwitch: ScopeSwitch
    @Binding var focus: DeckFocus?
    /// Opens a meeting at a transcript line or note.
    let onOpen: (UUID, UUID) -> Void
    let onToast: (String, String) -> Void

    @State private var draft = ""

    private static var bottomID: String { "archive-bottom" }
    private let prompts = [
        ("THIS WEEK’S ACTIONS", "What action items came up this week?"),
        ("ALL ACTIONS", "List every open action item"),
        ("LAST WEEK’S DECISIONS", "What decisions were made last week?"),
        ("OPEN QUESTIONS", "What open questions are unresolved?")
    ]

    private var canAsk: Bool { !job.isRunning && !controller.meetings.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
                scopeSwitch
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(prompts, id: \.0) { title, question in
                            smallKey(title) { controller.askArchive(question) }.disabled(!canAsk)
                        }
                    }
                }
                Spacer(minLength: 4)
                if !job.answers.isEmpty && !job.isRunning {
                    smallKey("CLEAR", tint: AppTheme.inkSecondary) { job.clear() }.help("Clear these answers")
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if job.answers.isEmpty && !job.isRunning && job.error == nil {
                            HardwareEmptyWell(
                                title: "ASK ALL \(controller.meetings.count) CALLS",
                                message: "Name a person, a topic or a period, such as “What has Daniel promised this month?” Answers quote your transcripts and notes, stay on this Mac, and are cleared when you quit.",
                                ledColor: AppTheme.signalOrange,
                                ledOn: true
                            )
                        }
                        ForEach(job.answers) { answerCard($0) }
                        if job.isRunning { pendingCard }
                        if let error = job.error { errorCard(error) }
                        Color.clear.frame(height: 4).id(Self.bottomID)
                    }
                    .frame(maxWidth: 740, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: job.isRunning) { _, running in
                    // Start a long answer at its question, not at its last line.
                    if running { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                    else if let last = job.answers.last, job.error == nil { proxy.scrollTo(last.id, anchor: .top) }
                }
            }
            if let unavailableReason {
                Text("\(unavailableReason) You can still ask for action items, decisions and open questions.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
            composer
        }
    }

    private func answerCard(_ answer: ArchiveAnswer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Text(">")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                Text(answer.question)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !answer.groups.isEmpty {
                    smallKey("COPY", tint: AppTheme.inkSecondary) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MarkdownExport.inert(answer.text), forType: .string)
                        onToast("doc.on.doc", "Copied answer")
                    }
                }
            }
            Text(answer.scope.uppercased())
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(AppTheme.inkTertiary)
                .help("What was searched for this answer")
            EtchedSeam(axis: .horizontal)
            ForEach(answer.groups) { group in
                VStack(alignment: .leading, spacing: 7) {
                    Button { if let first = group.lines.first { onOpen(group.meetingID, first.sourceID) } } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text(group.title)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(AppTheme.ink)
                                .multilineTextAlignment(.leading)
                            Text(group.date.formatted(date: .abbreviated, time: .omitted).uppercased())
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.inkTertiary)
                                .fixedSize()
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Open this call")
                    ForEach(group.lines) { line in
                        HStack(alignment: .top, spacing: 8) {
                            TranscriptJumpChip(time: line.time) { onOpen(group.meetingID, line.sourceID) }
                                .help("Open this moment")
                            Text(line.text)
                                .font(.system(size: 13))
                                .lineSpacing(2.5)
                                .foregroundStyle(AppTheme.ink.opacity(0.92))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 1)
                        }
                    }
                }
                .padding(.bottom, 4)
            }
            if let message = answer.message {
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .recessedWell(cornerRadius: 5)
        .id(answer.id)
    }

    private var pendingCard: some View {
        HStack(spacing: 6) {
            HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
            Text(job.question)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Text("SEARCHING…")
                .font(AppTheme.monoLabel(9, weight: .bold))
                .foregroundStyle(AppTheme.signalOrange)
            smallKey("CANCEL", tint: AppTheme.inkSecondary) { controller.cancelArchiveQuestion() }
        }
        .padding(13)
        .recessedWell(cornerRadius: 3.5, accentBorder: AppTheme.signalOrange.opacity(0.5))
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.callout)
                .foregroundStyle(AppTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                if !job.question.isEmpty {
                    smallKey("RETRY") { controller.askArchive(job.question) }.disabled(!canAsk)
                }
                smallKey("DISMISS", tint: AppTheme.inkSecondary) { job.dismissError() }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.ledAmber.opacity(0.11), in: RoundedRectangle(cornerRadius: 3.5))
        .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(AppTheme.ledAmber.opacity(0.38), lineWidth: 1))
    }

    private var composer: some View {
        HStack(spacing: 7) {
            HStack(spacing: 6) {
                Text(">")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                TextField("Ask a question about all calls…", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(1...4)
                    .disabled(!canAsk)
                    .deckFocus(.askAll, $focus)
                    .onSubmit(submit)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .recessedWell(cornerRadius: 3)
            Button(action: submit) {
                Image(systemName: job.isRunning ? "ellipsis" : "return")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 28)
            }
            .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
            .disabled(!canAsk || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Send question (Return)")
            .accessibilityLabel("Send question")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(LinearGradient(colors: [AppTheme.subBarTop, AppTheme.subBarBottom], startPoint: .top, endPoint: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(AppTheme.seam).frame(height: 1) }
    }

    private func submit() {
        guard canAsk, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        controller.askArchive(draft)
        draft = ""
    }

    private func smallKey(_ title: String, tint: Color = AppTheme.ink, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(tint)
                .padding(.horizontal, 8)
                .frame(height: 22)
        }
        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
        .fixedSize()
    }
}
