import Foundation
import SwiftUI

// MARK: - Speaker Model

struct SpeakerProfile: Identifiable, Codable, Hashable {
    let id: UUID
    var label: String
    var colorHex: String
    var isLocalUser: Bool
    var segmentCount: Int
    var totalSpeakingSeconds: TimeInterval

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

    var initials: String {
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
        "#3B82F6", // Blue
        "#10B981", // Emerald
        "#8B5CF6", // Violet
        "#F59E0B", // Amber
        "#EC4899", // Pink
        "#06B6D4", // Cyan
        "#EF4444", // Red
        "#84CC16"  // Lime
    ]

    static let localUserColorHex = "#6366F1" // Indigo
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
    var startTime: TimeInterval
    var endTime: TimeInterval
    var timestamp: Date
    var source: AudioChannelSource
    var confidence: Double?

    init(
        id: UUID = UUID(),
        speakerId: UUID,
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        timestamp: Date = Date(),
        source: AudioChannelSource = .remoteCall,
        confidence: Double? = nil
    ) {
        self.id = id
        self.speakerId = speakerId
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.timestamp = timestamp
        self.source = source
        self.confidence = confidence
    }

    var duration: TimeInterval {
        max(0.2, endTime - startTime)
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
    var startTime: TimeInterval
    var source: AudioChannelSource
}

// MARK: - Action Items & Summary

enum ActionItemPriority: String, Codable, CaseIterable, Hashable {
    case high = "High"
    case medium = "Medium"
    case low = "Low"

    var color: Color {
        switch self {
        case .high: return .red
        case .medium: return .orange
        case .low: return .blue
        }
    }
}

struct ActionItem: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var assignee: String
    var dueDate: String?
    var priority: ActionItemPriority
    var isCompleted: Bool

    init(
        id: UUID = UUID(),
        title: String,
        assignee: String = "Unassigned",
        dueDate: String? = nil,
        priority: ActionItemPriority = .medium,
        isCompleted: Bool = false
    ) {
        self.id = id
        self.title = title
        self.assignee = assignee
        self.dueDate = dueDate
        self.priority = priority
        self.isCompleted = isCompleted
    }
}

struct MeetingSummary: Codable, Hashable {
    var suggestedTitle: String
    var overview: String
    var keyDecisions: [String]
    var keyTopics: [String]
    var actionItems: [ActionItem]
    var openQuestions: [String]
    var generatedAt: Date
    var engineName: String

    init(
        suggestedTitle: String,
        overview: String,
        keyDecisions: [String],
        keyTopics: [String],
        actionItems: [ActionItem],
        openQuestions: [String] = [],
        generatedAt: Date = Date(),
        engineName: String
    ) {
        self.suggestedTitle = suggestedTitle
        self.overview = overview
        self.keyDecisions = keyDecisions
        self.keyTopics = keyTopics
        self.actionItems = actionItems
        self.openQuestions = openQuestions
        self.generatedAt = generatedAt
        self.engineName = engineName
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

    init(
        id: UUID = UUID(),
        title: String = "New Meeting",
        createdAt: Date = Date(),
        endedAt: Date? = nil,
        durationSeconds: TimeInterval = 0,
        sourceName: String = "System Audio",
        speakers: [SpeakerProfile] = [],
        segments: [TranscriptSegment] = [],
        summary: MeetingSummary? = nil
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
                last.endTime = max(last.endTime, seg.endTime)
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }
        if merged.count != segments.count { segments = merged }
    }

    func formattedTranscriptText() -> String {
        segments.map { seg in
            let name = speaker(for: seg.speakerId)?.label ?? "Speaker"
            return "[\(seg.formattedTime)] \(name): \(seg.text)"
        }.joined(separator: "\n")
    }

    func exportMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        lines.append("")
        lines.append("- **Date:** \(df.string(from: createdAt))")
        lines.append("- **Duration:** \(formattedDuration)")
        lines.append("- **Source:** \(sourceName)")
        if !speakers.isEmpty {
            lines.append("- **Participants:** \(speakers.map(\.label).joined(separator: ", "))")
        }
        lines.append("")

        if let summary {
            lines.append("## Summary")
            lines.append("")
            lines.append(summary.overview)
            lines.append("")

            if !summary.keyDecisions.isEmpty {
                lines.append("## Key Decisions")
                lines.append("")
                for decision in summary.keyDecisions {
                    lines.append("- \(decision)")
                }
                lines.append("")
            }

            if !summary.actionItems.isEmpty {
                lines.append("## Action Items")
                lines.append("")
                for item in summary.actionItems {
                    let check = item.isCompleted ? "x" : " "
                    let due = item.dueDate.map { " — *Due: \($0)*" } ?? ""
                    lines.append("- [\(check)] **\(item.assignee)**: \(item.title)\(due) (`\(item.priority.rawValue)`)")
                }
                lines.append("")
            }

            if !summary.openQuestions.isEmpty {
                lines.append("## Open Questions & Risks")
                lines.append("")
                for q in summary.openQuestions {
                    lines.append("- \(q)")
                }
                lines.append("")
            }
        }

        lines.append("## Transcript")
        lines.append("")
        for seg in segments {
            let name = speaker(for: seg.speakerId)?.label ?? "Speaker"
            lines.append("**[\(seg.formattedTime)] \(name):** \(seg.text)")
            lines.append("")
        }
        return lines.joined(separator: "\n")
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
