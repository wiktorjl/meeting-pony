import Foundation
import SwiftUI

// MARK: - Speaker Model

/// Links a meeting-local speaker to a saved identity without storing a voiceprint.
/// An absent field is reserved for recordings made before links were recorded.
enum SpeakerLink: Codable, Hashable {
    case unlinked
    case linked(UUID)
    case nameOnly(UUID)

    var profileID: UUID? {
        switch self {
        case .unlinked: return nil
        case .linked(let id), .nameOnly(let id): return id
        }
    }
}

struct SpeakerProfile: Identifiable, Codable, Hashable {
    let id: UUID
    var label: String
    var colorHex: String
    var isLocalUser: Bool
    var segmentCount: Int
    var totalSpeakingSeconds: TimeInterval
    var profileLink: SpeakerLink? = .unlinked

    init(
        id: UUID = UUID(),
        label: String,
        colorHex: String,
        isLocalUser: Bool = false,
        segmentCount: Int = 0,
        totalSpeakingSeconds: TimeInterval = 0
    ) {
        self.id = id
        self.label = label
        self.colorHex = colorHex
        self.isLocalUser = isLocalUser
        self.segmentCount = segmentCount
        self.totalSpeakingSeconds = totalSpeakingSeconds
    }

    var initials: String { Self.initials(for: label) }

    static func initials(for label: String) -> String {
        let parts = label.split(separator: " ")
        if parts.count >= 2 {
            return String(parts[0].prefix(1) + parts[1].prefix(1)).uppercased()
        }
        return String(label.prefix(2)).uppercased()
    }

    var color: Color {
        Color(hex: colorHex)
    }

    static let palette: [String] = [
        "#FF5500", // Signal Orange (OP-1 Encoder 1)
        "#2D7FF9", // Cobalt Blue (OP-1 Encoder 2)
        "#EAB308", // Ochre Yellow (OP-1 Encoder 3)
        "#22C55E", // Tape Mint (OP-1 Encoder 4)
        "#8E8E98", // Anodized Grey
        "#06B6D4", // Telemetry Cyan
        "#F97316", // Warm Amber
        "#A855F7"  // Studio Violet
    ]

    static let localUserColorHex = "#22C55E" // Tape Mint
}

// MARK: - Transcript Segment

enum AudioChannelSource: String, Codable, Hashable {
    case remoteCall
    case localMicrophone
    case importedAudio
    case liveDemo
}

struct TranscriptSegment: Identifiable, Codable, Hashable {
    let id: UUID
    var speakerId: UUID
    var text: String
    var translatedText: String?
    var startTime: TimeInterval
    var endTime: TimeInterval
    var timestamp: Date
    var source: AudioChannelSource
    var confidence: Double?

    init(
        id: UUID = UUID(),
        speakerId: UUID,
        text: String,
        translatedText: String? = nil,
        startTime: TimeInterval,
        endTime: TimeInterval,
        timestamp: Date = Date(),
        source: AudioChannelSource = .remoteCall,
        confidence: Double? = nil
    ) {
        self.id = id
        self.speakerId = speakerId
        self.text = text
        self.translatedText = translatedText
        self.startTime = startTime
        self.endTime = endTime
        self.timestamp = timestamp
        self.source = source
        self.confidence = confidence
    }

    var hasTranslation: Bool {
        guard let translatedText else { return false }
        return !translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func displayText(englishOnly: Bool) -> String {
        if englishOnly, let translatedText, !translatedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return translatedText
        }
        return text
    }

    func matchesSearch(_ query: String) -> Bool {
        if text.localizedStandardContains(query) { return true }
        if let translatedText, translatedText.localizedStandardContains(query) { return true }
        return false
    }

    var duration: TimeInterval {
        max(0.2, endTime - startTime)
    }

    /// New sentences can be appended to a turn while its earlier words are being edited.
    func correctedText(replacing original: String, with draft: String) -> String? {
        let correction = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, !correction.isEmpty, correction != original,
              text == original || text.hasPrefix(original + " ") else { return nil }
        return correction + text.dropFirst(original.count)
    }

    var formattedTime: String {
        let total = max(0, Int(startTime.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

// MARK: - Live Volatile Caption

struct VolatileCaption: Identifiable, Equatable {
    let id: String
    var speakerId: UUID
    var speakerLabel: String
    var colorHex: String
    var text: String
    var translatedText: String? = nil
    var startTime: TimeInterval
    var source: AudioChannelSource
    /// Set for this input only. An English microphone can accompany a translated call.
    var translatesToEnglish = false
    /// The sentence on this input that the words belong to (see `LiveTranscriptionEvent`).
    var utterance = 0
    /// True until the speaker model has heard enough of this sentence to say who is talking.
    /// Until then it has its own row and never joins another speaker's line.
    var isProvisional = false

    static let provisionalColorHex = "#8E8E93"

    /// Nil means this caption is waiting for its first translation.
    func displayText(englishOnly: Bool) -> String? {
        guard englishOnly && translatesToEnglish else { return text }
        guard let translatedText, !translatedText.isEmpty else { return nil }
        return translatedText
    }
}

// MARK: - Summary

struct MeetingSummary: Codable, Hashable {
    /// Markdown-ish text produced by the model.
    var text: String
    /// Name of the template used, or "Custom prompt".
    var templateName: String
    /// The system prompt the summary was generated with.
    var systemPrompt: String
    var generatedAt: Date

    init(text: String, templateName: String, systemPrompt: String, generatedAt: Date = Date()) {
        self.text = text
        self.templateName = templateName
        self.systemPrompt = systemPrompt
        self.generatedAt = generatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case text, templateName, systemPrompt, generatedAt
        // Legacy structured summary fields (pre-template versions)
        case overview, keyDecisions, actionItems, openQuestions
    }

    private struct LegacyActionItem: Decodable {
        var title: String
        var assignee: String?
        var dueDate: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = (try? c.decode(Date.self, forKey: .generatedAt)) ?? Date()
        if let text = try c.decodeIfPresent(String.self, forKey: .text) {
            self.text = text
            templateName = try c.decodeIfPresent(String.self, forKey: .templateName) ?? "Summary"
            systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? ""
            return
        }
        // Convert an old structured summary into plain text so it isn't lost.
        var lines: [String] = []
        if let overview = try? c.decode(String.self, forKey: .overview), !overview.isEmpty {
            lines += [overview, ""]
        }
        if let decisions = try? c.decode([String].self, forKey: .keyDecisions), !decisions.isEmpty {
            lines += ["## Decisions"] + decisions.map { "- \($0)" } + [""]
        }
        if let items = try? c.decode([LegacyActionItem].self, forKey: .actionItems), !items.isEmpty {
            lines += ["## Action items"] + items.map { item in
                let owner = item.assignee.map { "**\($0)**: " } ?? ""
                let due = item.dueDate.map { " (due \($0))" } ?? ""
                return "- \(owner)\(item.title)\(due)"
            } + [""]
        }
        if let questions = try? c.decode([String].self, forKey: .openQuestions), !questions.isEmpty {
            lines += ["## Open questions"] + questions.map { "- \($0)" }
        }
        text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        templateName = "Meeting notes"
        systemPrompt = ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(templateName, forKey: .templateName)
        try c.encode(systemPrompt, forKey: .systemPrompt)
        try c.encode(generatedAt, forKey: .generatedAt)
    }
}

// MARK: - Live & Recorded Q&A

struct MeetingQAEntry: Identifiable, Codable, Hashable {
    let id: UUID
    var question: String
    var answer: String
    var askedAt: Date
    /// Elapsed meeting time (seconds) when asked during a live recording, if applicable.
    var transcriptTime: TimeInterval?

    init(
        id: UUID = UUID(),
        question: String,
        answer: String,
        askedAt: Date = Date(),
        transcriptTime: TimeInterval? = nil
    ) {
        self.id = id
        self.question = question
        self.answer = answer
        self.askedAt = askedAt
        self.transcriptTime = transcriptTime
    }

    var formattedTranscriptTime: String? {
        guard let transcriptTime else { return nil }
        let total = max(0, Int(transcriptTime.rounded()))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}

// MARK: - Meeting Session

struct MeetingRecord: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var createdAt: Date
    var endedAt: Date?
    var durationSeconds: TimeInterval
    var sourceName: String
    var speakers: [SpeakerProfile]
    var segments: [TranscriptSegment]
    var summary: MeetingSummary?
    var qaHistory: [MeetingQAEntry]
    var tags: [String]
    var languageIdentifier: String?
    var translationTargetLanguage: String?
    /// Last time someone corrected the transcript (text, translation or speaker).
    var editedAt: Date?

    init(
        id: UUID = UUID(),
        title: String = "New Meeting",
        createdAt: Date = Date(),
        endedAt: Date? = nil,
        durationSeconds: TimeInterval = 0,
        sourceName: String = "System Audio",
        speakers: [SpeakerProfile] = [],
        segments: [TranscriptSegment] = [],
        summary: MeetingSummary? = nil,
        qaHistory: [MeetingQAEntry] = [],
        tags: [String] = [],
        languageIdentifier: String? = nil,
        translationTargetLanguage: String? = nil,
        editedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.sourceName = sourceName
        self.speakers = speakers
        self.segments = segments
        self.summary = summary
        self.qaHistory = qaHistory
        self.tags = tags
        self.languageIdentifier = languageIdentifier
        self.translationTargetLanguage = translationTargetLanguage
        self.editedAt = editedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, endedAt, durationSeconds, sourceName, speakers, segments, summary, qaHistory, tags
        case languageIdentifier, translationTargetLanguage, editedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        durationSeconds = try c.decode(TimeInterval.self, forKey: .durationSeconds)
        sourceName = try c.decode(String.self, forKey: .sourceName)
        speakers = try c.decode([SpeakerProfile].self, forKey: .speakers)
        segments = try c.decode([TranscriptSegment].self, forKey: .segments)
        summary = try c.decodeIfPresent(MeetingSummary.self, forKey: .summary)
        qaHistory = try c.decodeIfPresent([MeetingQAEntry].self, forKey: .qaHistory) ?? []
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        languageIdentifier = try c.decodeIfPresent(String.self, forKey: .languageIdentifier)
        translationTargetLanguage = try c.decodeIfPresent(String.self, forKey: .translationTargetLanguage)
        editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
    }

    var hasTranslations: Bool {
        segments.contains(where: \.hasTranslation)
    }

    /// The summary was generated before the last correction, so it may still quote old wording.
    var summaryPredatesEdits: Bool {
        guard let summary, let editedAt else { return false }
        return editedAt > summary.generatedAt
    }

    func speaker(for id: UUID) -> SpeakerProfile? {
        speakers.first { $0.id == id }
    }

    var formattedDuration: String {
        let total = max(0, Int(durationSeconds.rounded()))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    /// Joins consecutive segments from the same speaker (and channel) into a single turn.
    mutating func coalesceSpeakerTurns() {
        var merged: [TranscriptSegment] = []
        for seg in segments {
            if var last = merged.last, last.speakerId == seg.speakerId, last.source == seg.source {
                last.text += (last.text.hasSuffix(" ") ? "" : " ") + seg.text
                if let nextTr = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !nextTr.isEmpty {
                    if let prevTr = last.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines), !prevTr.isEmpty {
                        last.translatedText = prevTr + (prevTr.hasSuffix(" ") ? "" : " ") + nextTr
                    } else {
                        last.translatedText = nextTr
                    }
                }
                last.endTime = max(last.endTime, seg.endTime)
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }
        if merged.count != segments.count { segments = merged }
    }

    func formattedTranscriptText(englishOnly: Bool = false) -> String {
        segments.map { seg in
            let name = speaker(for: seg.speakerId)?.label ?? "Speaker"
            if englishOnly {
                return "[\(seg.formattedTime)] \(name): \(seg.displayText(englishOnly: true))"
            }
            if let translated = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translated.isEmpty, translated != seg.text {
                return "[\(seg.formattedTime)] \(name): \(seg.text)\n[\(seg.formattedTime)] \(name) (EN): \(translated)"
            }
            return "[\(seg.formattedTime)] \(name): \(seg.text)"
        }.joined(separator: "\n")
    }

    func exportMarkdown(englishOnly: Bool = false) -> String {
        // Every value comes from speech, the model, file names or typing, never from this app.
        let safe = MarkdownExport.inert
        var lines: [String] = []
        lines.append("# \(safe(title))")
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        lines.append("")
        lines.append("- **Date:** \(df.string(from: createdAt))")
        lines.append("- **Duration:** \(formattedDuration)")
        lines.append("- **Source:** \(safe(sourceName))")
        if let langID = languageIdentifier {
            let langName = SupportedSpeechLanguage.fullDisplayName(for: langID)
            if translationTargetLanguage != nil || hasTranslations {
                lines.append("- **Language:** \(langName) → English")
            } else {
                lines.append("- **Language:** \(langName)")
            }
        }
        if !speakers.isEmpty {
            lines.append("- **Participants:** \(speakers.map { safe($0.label) }.joined(separator: ", "))")
        }
        if !tags.isEmpty {
            lines.append("- **Tags:** \(tags.map { "#\(safe($0))" }.joined(separator: " "))")
        }
        lines.append("")

        if let summary, !summary.text.isEmpty {
            lines.append("## Summary")
            lines.append("")
            if summaryPredatesEdits {
                lines.append("> Generated before the transcript was last edited, so it may include wording that was since corrected.")
                lines.append("")
            }
            lines.append(safe(summary.text))
            lines.append("")
        }

        lines.append("## Transcript")
        lines.append("")
        for seg in segments {
            let name = safe(speaker(for: seg.speakerId)?.label ?? "Speaker")
            if englishOnly {
                lines.append("**[\(seg.formattedTime)] \(name):** \(safe(seg.displayText(englishOnly: true)))")
            } else {
                lines.append("**[\(seg.formattedTime)] \(name):** \(safe(seg.text))")
                if let translated = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty, translated != seg.text {
                    lines.append("> \(safe(translated))")
                }
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

/// Meeting text in exported or copied Markdown is untrusted: speech can steer the model's
/// output. Make it inert so a Markdown viewer can't fetch an image (which can carry meeting
/// details to a server), render raw HTML, or show a link that hides its destination.
enum MarkdownExport {
    static func inert(_ text: String) -> String {
        text.replacingOccurrences(of: "<", with: "\\<")
            .replacingOccurrences(of: "![", with: "!\\[")
            .replacingOccurrences(of: "](", with: "]\\(")
    }
}

// MARK: - Color Hex Helper

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (99, 102, 241)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: 1.0
        )
    }
}
