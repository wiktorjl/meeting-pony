import SwiftUI

// MARK: - Design Tokens

enum AppTheme {
    /// Signature rose accent matching the Meeting Pony icon.
    static let brandAccent = Color(hex: "#DB2777")
    static let recordingRed = Color(hex: "#EF4444")

    /// Subtle hairline border that adapts cleanly to light and dark modes.
    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    /// Quiet elevated card surface inside panels and inspectors.
    static func cardFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.03)
    }

    /// Subtle hover fill for interactive rows and transcript turns.
    static func hoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.032)
    }

    /// Active chip/pill fill.
    static func selectedChipFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.accentColor.opacity(0.22) : Color.accentColor.opacity(0.12)
    }
}

/// Printed linework for the recording cover. The quiet leading edge keeps titles readable.
struct RecordingCover: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: "#291829"), Color(hex: "#50263E"), Color(hex: "#893954")],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Canvas { context, size in
                let w = size.width, h = size.height
                for strand in 0..<32 {
                    let t = CGFloat(strand) / 31
                    var line = Path()
                    line.move(to: CGPoint(x: w * 0.30, y: h * (1.20 + t * 0.24)))
                    line.addCurve(to: CGPoint(x: w * 0.80, y: h * (0.46 + t * 0.40)),
                                  control1: CGPoint(x: w * 0.54, y: h * (1.32 - t * 0.32)),
                                  control2: CGPoint(x: w * 0.62, y: h * (-0.42 + t * 0.80)))
                    line.addCurve(to: CGPoint(x: w * 1.06, y: h * (-0.25 + t * 1.12)),
                                  control1: CGPoint(x: w * 0.92, y: h * (1.28 + t * 0.24)),
                                  control2: CGPoint(x: w * 0.97, y: h * (0.20 - t * 0.38)))
                    context.stroke(line, with: .color(Color(hex: "#FFBCBC").opacity(0.50)), lineWidth: 0.8)
                }
            }
            .mask(LinearGradient(colors: [.clear, .white], startPoint: .leading, endPoint: .trailing))
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

extension MeetingRecord {
    var sourceSymbol: String {
        if sourceName.hasPrefix("Imported:") { return "music.note" }
        if sourceName == "Demo Conference Call (3 Speakers)" { return "person.3.fill" }
        if sourceName.localizedCaseInsensitiveContains("microphone") { return "mic.fill" }
        return "speaker.wave.2.fill"
    }
}

// MARK: - Live Audio Visualizers (20 Hz Isolated)

/// Compact, silky-smooth reactive equalizer bars observing only `LiveMeters`.
struct LiveWaveformBars: View {
    @ObservedObject var meters: LiveMeters
    var barCount: Int = 5
    var maxHeight: CGFloat = 14
    var barWidth: CGFloat = 2.2
    var spacing: CGFloat = 2
    var tint: Color = AppTheme.recordingRed

    var body: some View {
        let samples = sampledLevels
        HStack(alignment: .center, spacing: spacing) {
            ForEach(0..<samples.count, id: \.self) { index in
                let level = samples[index]
                let height = max(3, CGFloat(level) * maxHeight)
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.45 + 0.55 * Double(level)))
                    .frame(width: barWidth, height: height)
            }
        }
        .frame(
            width: CGFloat(max(1, barCount)) * barWidth + CGFloat(max(0, barCount - 1)) * spacing,
            height: maxHeight
        )
        .animation(.easeOut(duration: 0.08), value: samples)
    }

    private var sampledLevels: [Float] {
        let wave = meters.waveform
        guard !wave.isEmpty, barCount > 0 else {
            return Array(repeating: 0.15, count: max(1, barCount))
        }
        let tail = Array(wave.suffix(barCount * 2))
        var result: [Float] = []
        result.reserveCapacity(barCount)
        for i in 0..<barCount {
            let start = (i * tail.count) / barCount
            let end = max(start + 1, ((i + 1) * tail.count) / barCount)
            let slice = tail[start..<min(end, tail.count)]
            let peak = slice.max() ?? 0.08
            // Gentle visual boost so normal conversation visibly animates
            let boosted = min(1.0, max(0.14, pow(peak, 0.72) * 1.35))
            result.append(boosted)
        }
        return result
    }
}

/// Subtle breathing crimson dot for active recording states.
/// Driven by `TimelineView` instead of `withAnimation(.repeatForever)` so parent layout
/// transitions (toolbar insertion, sidebar row insertion, window resize) never inherit
/// a repeating position animation and make the dot float.
struct PulsingRecordingDot: View {
    var size: CGFloat = 7
    private let cycleDuration: TimeInterval = 1.35

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let raw = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: cycleDuration) / cycleDuration
            let t = raw < 0 ? raw + 1 : raw
            let eased = t * t * (3 - 2 * t)
            let scale = 0.7 + (1.15 - 0.7) * eased
            let opacity = 0.85 * (1.0 - eased)

            ZStack {
                Circle()
                    .fill(AppTheme.recordingRed.opacity(0.32))
                    .frame(width: size * 2.1, height: size * 2.1)
                    .scaleEffect(scale)
                    .opacity(opacity)

                Circle()
                    .fill(AppTheme.recordingRed)
                    .frame(width: size, height: size)
            }
            .frame(width: size * 2, height: size * 2)
            .transaction { $0.animation = nil }
        }
        .frame(width: size * 2, height: size * 2)
    }
}

// MARK: - Speaker Visual Indicators

/// Compact cluster of tiny speaker color dots for sidebar rows.
struct SpeakerDotCluster: View {
    let speakers: [SpeakerProfile]
    var maxVisible: Int = 4

    var body: some View {
        let visible = Array(speakers.prefix(maxVisible))
        HStack(spacing: -2) {
            ForEach(visible) { speaker in
                Circle()
                    .fill(speaker.color)
                    .frame(width: 6.5, height: 6.5)
                    .overlay(
                        Circle()
                            .strokeBorder(Color(nsColor: .windowBackgroundColor).opacity(0.85), lineWidth: 1)
                    )
            }
            if speakers.count > maxVisible {
                Text("+\(speakers.count - maxVisible)")
                    .font(.system(size: 9, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 4)
            }
        }
    }
}

// MARK: - Tag Styling

enum TagStyle {
    private static let palette: [Color] = [
        Color(hex: "#3B82F6"), // Blue
        Color(hex: "#10B981"), // Emerald
        Color(hex: "#8B5CF6"), // Violet
        Color(hex: "#F59E0B"), // Amber
        Color(hex: "#EC4899"), // Pink
        Color(hex: "#06B6D4"), // Cyan
        Color(hex: "#6366F1"), // Indigo
        Color(hex: "#14B8A6")  // Teal
    ]

    /// Stable, deterministic accent color for a tag name (case-insensitive).
    static func color(for tag: String) -> Color {
        var hash: UInt64 = 5381
        for byte in tag.lowercased().utf8 {
            hash = ((hash &<< 5) &+ hash) &+ UInt64(byte)
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

// MARK: - Floating Toast Banner

struct ToastMessage: Equatable, Identifiable {
    let id = UUID()
    let icon: String
    let text: String
    var actionTitle: String? = nil
}

struct ToastPill: View {
    let toast: ToastMessage
    var onAction: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: toast.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(toast.text)
                .font(.callout.weight(.medium))
                .foregroundStyle(.primary)

            if let actionTitle = toast.actionTitle, let onAction {
                Button(actionTitle) {
                    onAction()
                }
                .buttonStyle(.plain)
                .font(.callout.weight(.semibold))
                .foregroundStyle(AppTheme.brandAccent)
                .padding(.leading, 4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: Capsule())
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
    }
}

// MARK: - Chronological Sidebar Grouping

struct MeetingDateSection: Identifiable {
    let id: String
    let title: String
    let meetings: [MeetingRecord]

    static func group(_ meetings: [MeetingRecord], activeID: UUID?, paused: Bool = false) -> [MeetingDateSection] {
        let calendar = Calendar.current
        let now = Date()

        var buckets: [(id: String, title: String, items: [MeetingRecord])] = []
        var indexByID: [String: Int] = [:]

        for meeting in meetings {
            let key: String
            let title: String

            if meeting.id == activeID {
                key = "0-live"
                title = paused ? "Paused" : "Recording Now"
            } else if calendar.isDateInToday(meeting.createdAt) {
                key = "1-today"
                title = "Today"
            } else if calendar.isDateInYesterday(meeting.createdAt) {
                key = "2-yesterday"
                title = "Yesterday"
            } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: now),
                      meeting.createdAt >= weekAgo {
                key = "3-week"
                title = "Previous 7 Days"
            } else {
                let comps = calendar.dateComponents([.year, .month], from: meeting.createdAt)
                let y = comps.year ?? 0
                let m = comps.month ?? 0
                key = String(format: "4-%04d-%02d", 9999 - y, 99 - m)
                title = meeting.createdAt.formatted(.dateTime.month(.wide).year())
            }

            if let idx = indexByID[key] {
                buckets[idx].items.append(meeting)
            } else {
                indexByID[key] = buckets.count
                buckets.append((id: key, title: title, items: [meeting]))
            }
        }

        return buckets.map { MeetingDateSection(id: $0.id, title: $0.title, meetings: $0.items) }
    }
}

// MARK: - Duration Formatting Helper

extension TimeInterval {
    var conciseSpeakingDuration: String {
        let total = max(0, Int(self.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins >= 60 {
            let hrs = mins / 60
            let remMins = mins % 60
            return "\(hrs)h \(remMins)m"
        } else if mins > 0 {
            return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m"
        } else {
            return "\(secs)s"
        }
    }
}
