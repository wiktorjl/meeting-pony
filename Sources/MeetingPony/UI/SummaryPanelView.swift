import AppKit
import SwiftUI

/// Pick a template (or write a custom system prompt), generate, and read the summary.
struct SummaryPanelView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var job: SummaryJob
    let meeting: MeetingRecord

    @AppStorage("summaryTemplateID") private var templateID = SummaryTemplate.default.id
    @AppStorage("customSummaryPrompt") private var customPrompt = ""

    private static let customID = "custom"

    private var isCustom: Bool { templateID == Self.customID }
    private var template: SummaryTemplate {
        SummaryTemplate.all.first { $0.id == templateID } ?? .default
    }
    private var systemPrompt: String { isCustom ? customPrompt : template.systemPrompt }
    private var isRunningHere: Bool { job.isRunning && job.meetingID == meeting.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Summarize as", selection: $templateID) {
                ForEach(SummaryTemplate.all) { Text($0.name).tag($0.id) }
                Divider()
                Text("Custom Prompt…").tag(Self.customID)
            }

            if isCustom {
                TextEditor(text: $customPrompt)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 90, maxHeight: 180)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                    .overlay(alignment: .topLeading) {
                        if customPrompt.isEmpty {
                            Text("Describe how the transcript should be summarized, e.g. \u{201C}List every customer objection and how it was answered.\u{201D}")
                                .font(.callout)
                                .foregroundStyle(.tertiary)
                                .padding(11)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            }

            Button {
                controller.summarize(
                    meetingID: meeting.id,
                    templateName: isCustom ? "Custom prompt" : template.name,
                    systemPrompt: systemPrompt
                )
            } label: {
                Text(meeting.summary == nil ? "Summarize" : "Summarize Again")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(
                job.isRunning
                    || meeting.segments.isEmpty
                    || systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )

            Divider()

            ScrollView {
                result
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
    }

    @ViewBuilder
    private var result: some View {
        if isRunningHere {
            VStack(alignment: .leading, spacing: 10) {
                ProgressView().controlSize(.small)
                if !job.text.isEmpty { MarkdownText(text: job.text) }
            }
        } else if let error = job.error, job.meetingID == meeting.id {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        } else if let summary = meeting.summary {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(summary.templateName) · \(summary.generatedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(summary.text, forType: .string)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                MarkdownText(text: summary.text)
            }
        } else if meeting.segments.isEmpty {
            Text("There's nothing to summarize yet.")
                .foregroundStyle(.secondary)
        } else {
            Text("Choose a template or write your own prompt, then press Summarize.")
                .foregroundStyle(.secondary)
        }
    }
}

/// Renders the light Markdown the model produces: headings, bullet / numbered lists and inline styles.
struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                lineView(line)
            }
        }
        .textSelection(.enabled)
    }

    private var lines: [Substring] {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    @ViewBuilder
    private func lineView(_ raw: Substring) -> some View {
        let indent = CGFloat(raw.prefix { $0 == " " || $0 == "\t" }.count / 2) * 14
        let line = raw.trimmingCharacters(in: .whitespaces)

        if line.hasPrefix("#") {
            Text(inline(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
                .font(.headline)
                .padding(.top, 6)
        } else if let marker = listMarker(line) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker.symbol).foregroundStyle(.secondary)
                Text(inline(marker.rest))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, indent)
        } else {
            Text(inline(line))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func listMarker(_ line: String) -> (symbol: String, rest: String)? {
        for bullet in ["- ", "* ", "• "] where line.hasPrefix(bullet) {
            return ("•", line.dropFirst(bullet.count).trimmingCharacters(in: .whitespaces))
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, line.dropFirst(digits.count).hasPrefix(". ") {
            return ("\(digits).", line.dropFirst(digits.count + 2).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(s)
    }
}
