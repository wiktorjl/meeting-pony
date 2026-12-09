import AppKit
import SwiftUI

/// Pick a template (or write a custom system prompt), generate, and read the on-device summary.
struct SummaryPanelView: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var job: SummaryJob
    let meeting: MeetingRecord
    var onToast: (String, String) -> Void = { _, _ in }

    @Environment(\.colorScheme) private var colorScheme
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
            && unavailableReason == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Inspector Header
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [AppTheme.brandAccent, Color(hex: "#8B5CF6")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Text("Summary")
                    .font(.system(size: 23, weight: .semibold, design: .serif))
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                if let summary = meeting.summary, !isRunningHere {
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
                }
            }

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
                            Text(meeting.summary == nil ? "Generate Summary" : "Regenerate")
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
        .padding(16)
        .animation(.easeOut(duration: 0.18), value: isCustom)
        .onChange(of: meeting.id) { _, _ in
            copiedRecently = false
        }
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
        NSPasteboard.general.setString(text, forType: .string)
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

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(s)
    }
}
