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

    private enum CodingKeys: String, CodingKey {
        case unlinked
        case linked
        case nameOnly
    }

    private enum EmptyCodingKeys: CodingKey {}

    private enum AssociatedValueKeys: String, CodingKey {
        case _0
    }

    init(from decoder: Decoder) throws {
        // Preserve compatibility with Swift's synthesized enum format:
        // {"unlinked":{}}, {"linked":{"_0":"UUID"}}, {"nameOnly":{"_0":"UUID"}}
        // Unknown cases or malformed values fall back to .unlinked rather than dropping the transcript.
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = .unlinked
            return
        }
        if container.contains(.linked),
           let nested = try? container.nestedContainer(keyedBy: AssociatedValueKeys.self, forKey: .linked),
           let id = try? nested.decode(UUID.self, forKey: ._0) {
            self = .linked(id)
        } else if container.contains(.nameOnly),
                  let nested = try? container.nestedContainer(keyedBy: AssociatedValueKeys.self, forKey: .nameOnly),
                  let id = try? nested.decode(UUID.self, forKey: ._0) {
            self = .nameOnly(id)
        } else {
            self = .unlinked
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unlinked:
            _ = container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .unlinked)
        case .linked(let id):
            var nested = container.nestedContainer(keyedBy: AssociatedValueKeys.self, forKey: .linked)
            try nested.encode(id, forKey: ._0)
        case .nameOnly(let id):
            var nested = container.nestedContainer(keyedBy: AssociatedValueKeys.self, forKey: .nameOnly)
            try nested.encode(id, forKey: ._0)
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
    /// No acoustic match. Never enroll or treat this bucket as a task owner.
    var isUnidentified: Bool?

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

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = AudioChannelSource(rawValue: raw) ?? .remoteCall
    }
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
    var uncertainWords: [String]?
    var alternativeText: String?
    var reviewed: Bool?

    var needsReview: Bool {
        reviewed != true && ((confidence ?? 1) < 0.76 || uncertainWords?.isEmpty == false)
    }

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

    func continues(_ previous: TranscriptSegment?) -> Bool {
        guard let previous else { return false }
        return previous.speakerId == speakerId && previous.source == source && startTime - previous.endTime < 12
    }

    var formattedTime: String { Self.timecode(startTime) }
    var formattedEndTime: String { Self.timecode(endTime) }

    private static func timecode(_ time: Double) -> String {
        let total = max(0, Int(time.rounded()))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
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
    var citations: [NoteCitation]?
    var through: TimeInterval?

    init(text: String, templateName: String, systemPrompt: String, generatedAt: Date = Date()) {
        self.text = text
        self.templateName = templateName
        self.systemPrompt = systemPrompt
        self.generatedAt = generatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case text, templateName, systemPrompt, generatedAt, citations, through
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
        citations = try c.decodeIfPresent([NoteCitation].self, forKey: .citations)
        through = try c.decodeIfPresent(Double.self, forKey: .through)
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
        try c.encodeIfPresent(citations, forKey: .citations)
        try c.encodeIfPresent(through, forKey: .through)
    }
}

// MARK: - Live & Recorded Q&A

struct MeetingQAEntry: Identifiable, Codable, Hashable {
    let id: UUID
    var question: String
    var answer: String
    var askedAt: Date
    var citations: [NoteCitation]?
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

// MARK: - Your Own Notes

/// Something the user typed about a meeting. Unlike the summary, only the user changes it.
struct UserNote: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var text: String
    /// Position in the recording the note is about, or nil when it isn't about a moment.
    var time: TimeInterval?
    var createdAt: Date

    init(id: UUID = UUID(), text: String, time: TimeInterval? = nil, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.time = time
        self.createdAt = createdAt
    }

    var formattedTime: String? { time.map(MeetingRecord.formatDuration) }

    /// Notes about a moment in recording order, then the rest in the order they were written.
    static func ordered(_ notes: [UserNote]) -> [UserNote] {
        notes.sorted { a, b in
            switch (a.time, b.time) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.createdAt < b.createdAt
            }
        }
    }
}

// MARK: - Meeting Session

struct MeetingRecord: Identifiable, Codable, Hashable {
    static let currentSchemaVersion = 3

    /// The oldest version that can save this meeting without losing anything. Version 2 apps drop
    /// `userNotes`, so only meetings with notes are closed to them.
    var requiredSchemaVersion: Int { userNotes.isEmpty ? 2 : 3 }

    let id: UUID
    var title: String
    var createdAt: Date
    var endedAt: Date?
    var durationSeconds: TimeInterval
    var sourceName: String
    var speakers: [SpeakerProfile]
    var segments: [TranscriptSegment]
    /// Older, manually generated digests are kept separately from the automatic overview.
    var summary: MeetingSummary?
    var topicSummary: RecordingSummary?
    var liveNotes: MeetingNotes?
    var microphoneEchoes: MicrophoneEchoes?
    var qaHistory: [MeetingQAEntry]
    var tags: [String]
    var languageIdentifier: String?
    var translationTargetLanguage: String?
    /// Last time someone corrected the transcript (text, translation or speaker).
    var editedAt: Date?
    var schemaVersion: Int = MeetingRecord.currentSchemaVersion
    /// Declared total duration of an imported audio file, used to detect partial/cut-off imports.
    var expectedDurationSeconds: TimeInterval? = nil
    /// Non-nil when an audio import ended early due to a read error.
    var importFailureMessage: String? = nil
    /// Version of the startup playback-echo sweep already applied to this meeting.
    var echoSweepVersion: Int? = nil
    /// Locale identifier used for the local microphone when different from the call language.
    var microphoneLanguageIdentifier: String? = nil
    /// The user's own notes, kept in `UserNote.ordered` order.
    var userNotes: [UserNote] = []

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
        editedAt: Date? = nil,
        schemaVersion: Int = MeetingRecord.currentSchemaVersion,
        expectedDurationSeconds: TimeInterval? = nil,
        importFailureMessage: String? = nil,
        echoSweepVersion: Int? = nil,
        microphoneLanguageIdentifier: String? = nil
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
        self.schemaVersion = schemaVersion
        self.expectedDurationSeconds = expectedDurationSeconds
        self.importFailureMessage = importFailureMessage
        self.echoSweepVersion = echoSweepVersion
        self.microphoneLanguageIdentifier = microphoneLanguageIdentifier
    }

    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, endedAt, durationSeconds, sourceName, speakers, segments, summary, qaHistory, tags
        case languageIdentifier, translationTargetLanguage, editedAt, liveNotes, topicSummary, microphoneEchoes
        case schemaVersion, expectedDurationSeconds, importFailureMessage, echoSweepVersion, microphoneLanguageIdentifier
        case userNotes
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
        microphoneEchoes = try? c.decodeIfPresent(MicrophoneEchoes.self, forKey: .microphoneEchoes)
        if let notes = try? c.decode(MeetingNotes.self, forKey: .liveNotes), notes.isValid(for: segments) {
            liveNotes = notes
        }
        if let saved = try? c.decode(RecordingSummary.self, forKey: .topicSummary), saved.isValid(for: segments) {
            topicSummary = saved
        }
        qaHistory = try c.decodeIfPresent([MeetingQAEntry].self, forKey: .qaHistory) ?? []
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        languageIdentifier = try c.decodeIfPresent(String.self, forKey: .languageIdentifier)
        translationTargetLanguage = try c.decodeIfPresent(String.self, forKey: .translationTargetLanguage)
        editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        expectedDurationSeconds = try? c.decodeIfPresent(TimeInterval.self, forKey: .expectedDurationSeconds)
        importFailureMessage = try? c.decodeIfPresent(String.self, forKey: .importFailureMessage)
        echoSweepVersion = try? c.decodeIfPresent(Int.self, forKey: .echoSweepVersion)
        microphoneLanguageIdentifier = try? c.decodeIfPresent(String.self, forKey: .microphoneLanguageIdentifier)
        userNotes = try c.decodeIfPresent([UserNote].self, forKey: .userNotes) ?? []
    }

    var hasTranslations: Bool {
        segments.contains(where: \.hasTranslation)
    }

    func sourceLocale(for segment: TranscriptSegment) -> String? {
        if segment.source == .localMicrophone {
            return microphoneLanguageIdentifier ?? languageIdentifier
        }
        return languageIdentifier
    }

    func needsEnglishTranslation(_ segment: TranscriptSegment) -> Bool {
        guard !segment.hasTranslation, let locale = sourceLocale(for: segment) else { return false }
        return !SupportedSpeechLanguage.isEnglishLocale(locale)
            && !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True when the recording never reached a clean stop (UI should exclude the currently active recording).
    var isInterrupted: Bool {
        endedAt == nil
    }

    /// True when an imported audio file failed mid-read or stopped noticeably short of its declared duration.
    var isPartialImport: Bool {
        if importFailureMessage != nil { return true }
        if let expected = expectedDurationSeconds, expected > durationSeconds + 1.0 {
            return true
        }
        return false
    }

    /// Human-readable status summary for a partial or failed audio import, or `nil` when complete.
    var partialImportStatusText: String? {
        guard isPartialImport else { return nil }
        if let expected = expectedDurationSeconds, expected > 0 {
            let readText = Self.formatDuration(durationSeconds)
            let expectedText = Self.formatDuration(expected)
            if importFailureMessage != nil {
                return "Stopped at \(readText) of \(expectedText)"
            }
            return "Imported \(readText) of \(expectedText)"
        }
        if importFailureMessage != nil {
            return "Import stopped early"
        }
        return "Partial import"
    }

    /// The summary was generated before the last correction, so it may still quote old wording.
    var summaryPredatesEdits: Bool {
        guard let summary else { return false }
        if let editedAt, editedAt > summary.generatedAt { return true }
        if let through = summary.through { return segments.contains { $0.endTime > through } }
        return false
    }

    func speaker(for id: UUID) -> SpeakerProfile? {
        speakers.first { $0.id == id }
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    var formattedDuration: String {
        Self.formatDuration(durationSeconds)
    }

    private func shouldMarkUntranslated(_ seg: TranscriptSegment) -> Bool {
        guard translationTargetLanguage != nil || hasTranslations else { return false }
        guard !seg.hasTranslation else { return false }
        if seg.source == .localMicrophone,
           let micLang = microphoneLanguageIdentifier,
           micLang.lowercased().hasPrefix("en") {
            return false
        }
        return true
    }

    func formattedTranscriptText(englishOnly: Bool = false) -> String {
        segments.map { seg in
            let name = speaker(for: seg.speakerId)?.label ?? "Speaker"
            if englishOnly {
                let suffix = shouldMarkUntranslated(seg) ? " (untranslated)" : ""
                return "[\(seg.formattedTime)] \(name): \(seg.displayText(englishOnly: true))\(suffix)"
            }
            if let translated = seg.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translated.isEmpty, translated != seg.text {
                return "[\(seg.formattedTime)] \(name): \(seg.text)\n[\(seg.formattedTime)] \(name) (EN): \(translated)"
            }
            return "[\(seg.formattedTime)] \(name): \(seg.text)"
        }.joined(separator: "\n")
    }

    private static var automaticTitleFormat: DateFormatter {
        let df = DateFormatter()
        df.dateFormat = "MMM d, h:mm a"
        return df
    }

    /// What a recording is called until the user names it.
    static func automaticTitle(for date: Date) -> String { automaticTitleFormat.string(from: date) }

    /// The user hasn't named this recording: its title is only a date and time.
    var hasAutomaticTitle: Bool { Self.automaticTitleFormat.date(from: title) != nil }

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
        if let partialStatus = partialImportStatusText {
            if let failure = importFailureMessage, !failure.isEmpty {
                lines.append("- **Status:** \(partialStatus) — \(safe(failure))")
            } else {
                lines.append("- **Status:** \(partialStatus)")
            }
        } else if isInterrupted {
            lines.append("- **Status:** Recording was interrupted before finishing.")
        }
        if let langID = languageIdentifier {
            let langName = SupportedSpeechLanguage.fullDisplayName(for: langID)
            if translationTargetLanguage != nil || hasTranslations {
                lines.append("- **Language:** \(langName) → English")
            } else {
                lines.append("- **Language:** \(langName)")
            }
        }
        let activeSpeakerIDs = Set(segments.map(\.speakerId))
        let participants = speakers.filter { $0.isUnidentified != true && activeSpeakerIDs.contains($0.id) }
        if !participants.isEmpty {
            lines.append("- **Participants:** \(participants.map { safe($0.label) }.joined(separator: ", "))")
        }
        if !tags.isEmpty {
            lines.append("- **Tags:** \(tags.map { "#\(safe($0))" }.joined(separator: " "))")
        }
        lines.append("")

        let hasTopicSummary = topicSummary.map { !$0.topics.isEmpty } ?? false
        if hasTopicSummary, let topicSummary {
            lines += ["## Summary", "", safe(topicSummary.report(in: self).text), ""]
        }
        if let summary, !summary.text.isEmpty {
            lines.append(hasTopicSummary ? "## Previously saved summary" : "## Summary")
            lines.append("")
            if summaryPredatesEdits {
                lines.append("> Generated before the transcript was last edited, so it may include wording that was since corrected.")
                lines.append("")
            }
            lines.append(safe(summary.text))
            lines.append("")
        }

        if !userNotes.isEmpty {
            lines += ["## My notes", ""]
            for note in userNotes {
                // Keep a note with several lines inside its bullet.
                let body = safe(note.text).components(separatedBy: .newlines).joined(separator: "\n  ")
                lines.append("- " + (note.formattedTime.map { "**[\($0)]** " } ?? "") + body)
            }
            lines.append("")
        }

        lines.append("## Transcript")
        lines.append("")
        for seg in segments {
            let name = safe(speaker(for: seg.speakerId)?.label ?? "Speaker")
            if englishOnly {
                let suffix = shouldMarkUntranslated(seg) ? " (untranslated)" : ""
                lines.append("**[\(seg.formattedTime)] \(name):** \(safe(seg.displayText(englishOnly: true)))\(suffix)")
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
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "<", with: "\\<")
            .replacingOccurrences(of: "![", with: "!\\[")
            .replacingOccurrences(of: "](", with: "]\\(")
            .replacingOccurrences(of: "][", with: "]\\[")
        return escaped.replacingOccurrences(
            of: #"(?m)^([ \t>]*)\[([^\]\n]+)\]:"#,
            with: #"$1\\[$2]:"#,
            options: .regularExpression
        )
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
