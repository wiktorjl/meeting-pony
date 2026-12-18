import SwiftUI

// MARK: - Hardware Finish Selection

enum HardwareFinish: String, CaseIterable, Identifiable {
    case system
    case fieldAluminum
    case opxyStealth

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "Auto (Field / OP-XY)"
        case .fieldAluminum: return "Field Aluminum (Light)"
        case .opxyStealth: return "OP-XY Stealth (Dark)"
        }
    }

    var shortCode: String {
        switch self {
        case .system: return "AUTO"
        case .fieldAluminum: return "AL"
        case .opxyStealth: return "XY"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .fieldAluminum: return .light
        case .opxyStealth: return .dark
        }
    }

    var next: HardwareFinish {
        switch self {
        case .system: return .fieldAluminum
        case .fieldAluminum: return .opxyStealth
        case .opxyStealth: return .system
        }
    }
}

// MARK: - Teenage Engineering Design Tokens (Field Aluminum + OP-XY Stealth)

enum AppTheme {
    /// Signature Teenage Engineering Signal Orange (REC, active triggers, playhead).
    static let brandAccent = Color(hex: "#FF5500")
    static let signalOrange = Color(hex: "#FF5500")
    static let signalOrangeBorder = Color(hex: "#D44700")
    static let signalOrangeShadow = Color(hex: "#B33B00")
    static let recordingRed = Color(hex: "#FF5500")

    /// OP-1 / Field encoder functional accents.
    static let encoderBlue = Color(hex: "#2D7FF9")
    static let encoderOchre = Color(hex: "#EAB308")
    static let encoderMint = Color(hex: "#22C55E")
    static let encoderGrey = Color(hex: "#8E8E98")
    static let ledAmber = Color(hex: "#F59E0B")

    // MARK: Matte Chassis & Recessed Wells

    /// Main instrument surface (Field Aluminum warm off-white / OP-XY carbon black).
    static func chassis(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#141416") : Color(hex: "#ECECE8")
    }

    /// Sidebar, toolbar & inspector deck surface.
    static func chassisAlt(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#101012") : Color(hex: "#E3E3DE")
    }

    /// Recessed wells (search inputs, rocker troughs, digest readout wells).
    static func well(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#0B0B0D") : Color(hex: "#DADAD4")
    }

    /// Tactile hardware keycap fill.
    static func keyFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#1F1F23") : Color(hex: "#F4F4F0")
    }

    /// Keycap hover surface.
    static func keyHoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#28282E") : Color(hex: "#FFFFFF")
    }

    /// Keycap outer border.
    static func keyBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#303036") : Color(hex: "#C4C4BC")
    }

    /// Bottom drop-edge shadow on keycaps.
    static func keyShadow(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#070709") : Color(hex: "#BDBDB4")
    }

    /// Top micro-bevel highlight on keycaps.
    static func keyBevel(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.85)
    }

    /// Crisp 1px machined hairline divider.
    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#28282E") : Color(hex: "#CFCFC8")
    }

    /// Subtle row hairline inside lists and logs.
    static func hairlineSoft(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#202026") : Color(hex: "#DCDCD5")
    }

    /// Quiet card/panel fill.
    static func cardFill(_ scheme: ColorScheme) -> Color {
        well(scheme)
    }

    /// Subtle hover fill for interactive rows and transcript turns.
    static func hoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#1C1C20") : Color(hex: "#E5E5DF")
    }

    /// Selected sidebar memory slot fill.
    static func selectedRowFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#222227") : Color(hex: "#FFFFFF")
    }

    /// Active chip/pad orange tint.
    static func selectedChipFill(_ scheme: ColorScheme) -> Color {
        signalOrange.opacity(scheme == .dark ? 0.18 : 0.11)
    }

    // MARK: Ink Hierarchy

    static func ink(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#F2F2EE") : Color(hex: "#161618")
    }

    static func inkSecondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#A0A0AA") : Color(hex: "#54545A")
    }

    static func inkTertiary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#64646E") : Color(hex: "#82828A")
    }

    // MARK: Recessed OLED Screen (Always High-Contrast Dark)

    static func oledBg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#070709") : Color(hex: "#0C0C0E")
    }

    static func oledBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#2D2D34") : Color(hex: "#26262A")
    }

    static let oledInk = Color(hex: "#F5F5F2")
    static let oledDim = Color(hex: "#76767E")

    // MARK: Dymo Embossed Tag Tokens

    static func dymoActiveBg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#F0F0EC") : Color(hex: "#1E1E21")
    }

    static func dymoActiveFg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: "#121214") : Color(hex: "#F4F4F0")
    }

    // MARK: Typography Helpers

    static func monoLabel(_ size: CGFloat = 10, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - Hardware UI Primitives

/// Pinhole hardware LED indicator with optional glow and blink.
struct HardwareLED: View {
    let color: Color
    var isOn: Bool = true
    var size: CGFloat = 5.5
    var pulsing: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if pulsing && isOn {
            TimelineView(.animation(minimumInterval: 1.0 / 12.0)) { context in
                let phase = Int(context.date.timeIntervalSinceReferenceDate * 1.8) % 2
                let lit = phase == 0
                ledDot(lit: lit)
                    .transaction { $0.animation = nil }
            }
            .frame(width: size, height: size)
        } else {
            ledDot(lit: isOn)
                .frame(width: size, height: size)
        }
    }

    private func ledDot(lit: Bool) -> some View {
        let glowOpacity: Double = colorScheme == .dark ? 0.72 : 0.28
        let glowRadius: CGFloat = colorScheme == .dark ? 3.0 : 1.2
        return Circle()
            .fill(lit ? color : AppTheme.inkTertiary(colorScheme).opacity(0.35))
            .frame(width: size, height: size)
            .shadow(color: lit ? color.opacity(glowOpacity) : .clear, radius: lit ? glowRadius : 0)
    }
}

/// Tactile Teenage Engineering keycap button style (flat matte key, crisp 1px top highlight, 1px press depression).
struct HardwareKeyButtonStyle: ButtonStyle {
    enum Variant {
        case standard
        case orange
        case active
    }

    var variant: Variant = .standard
    var cornerRadius: CGFloat = 4
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillColor(pressed: pressed))
            )
            .overlay(alignment: .top) {
                if !pressed {
                    Rectangle()
                        .fill(topBevelColor)
                        .frame(height: 1)
                        .padding(.horizontal, cornerRadius)
                        .padding(.top, 1)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .shadow(
                color: pressed ? .clear : shadowColor,
                radius: 0,
                x: 0,
                y: pressed ? 0 : 1
            )
            .offset(y: pressed ? 1 : 0)
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.08), value: isHovered)
    }

    private func fillColor(pressed: Bool) -> Color {
        switch variant {
        case .orange:
            return pressed ? AppTheme.signalOrangeBorder : (isHovered ? Color(hex: "#FF6418") : AppTheme.signalOrange)
        case .active:
            return AppTheme.selectedChipFill(colorScheme)
        case .standard:
            if pressed { return AppTheme.well(colorScheme) }
            return isHovered ? AppTheme.keyHoverFill(colorScheme) : AppTheme.keyFill(colorScheme)
        }
    }

    private var borderColor: Color {
        switch variant {
        case .orange: return AppTheme.signalOrangeBorder
        case .active: return AppTheme.signalOrange
        case .standard: return AppTheme.keyBorder(colorScheme)
        }
    }

    private var shadowColor: Color {
        switch variant {
        case .orange: return AppTheme.signalOrangeShadow
        case .active, .standard: return AppTheme.keyShadow(colorScheme)
        }
    }

    private var topBevelColor: Color {
        switch variant {
        case .orange: return Color.white.opacity(0.28)
        case .active, .standard: return AppTheme.keyBevel(colorScheme)
        }
    }
}

/// Recessed two-position mechanical rocker switch (TAPES/VOICES, QUERY/DIGEST).
struct HardwareRockerSwitch<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let label: String
        var badge: String? = nil
        var id: Value { value }
    }

    @Binding var selection: Value
    let options: [Option]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let active = selection == option.value
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = option.value
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(option.label)
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.8)
                        if let badge = option.badge {
                            Text(badge)
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(
                                    active ? AppTheme.signalOrange.opacity(0.2) : AppTheme.hairline(colorScheme),
                                    in: RoundedRectangle(cornerRadius: 2)
                                )
                                .foregroundStyle(active ? AppTheme.signalOrange : AppTheme.inkSecondary(colorScheme))
                        }
                    }
                    .foregroundStyle(active ? AppTheme.ink(colorScheme) : AppTheme.inkTertiary(colorScheme))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(
                        active ? AppTheme.keyFill(colorScheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(active ? AppTheme.keyBorder(colorScheme) : Color.clear, lineWidth: 1)
                    )
                    .shadow(color: active ? AppTheme.keyShadow(colorScheme) : .clear, radius: 0, y: 1)
                    .contentShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - TP-7 Motorized Tape Reel & 1-Bit Vector Pony

/// TP-7 inspired machined 3-spoke tape reel for the recessed OLED deck.
/// Uses `TimelineView` when spinning so parent layout changes never cause floating animations.
struct TP7TapeReelView: View {
    let isSpinning: Bool
    var size: CGFloat = 62

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(hex: "#141417"))
                .overlay(Circle().strokeBorder(Color(hex: "#2A2A30"), lineWidth: 1))

            if isSpinning {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let angle = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: 3.4) / 3.4 * 360.0
                    reelCanvas
                        .rotationEffect(.degrees(angle))
                        .transaction { $0.animation = nil }
                }
                .frame(width: size - 8, height: size - 8)
            } else {
                reelCanvas
                    .frame(width: size - 8, height: size - 8)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var reelCanvas: some View {
        Canvas { context, sz in
            let center = CGPoint(x: sz.width / 2, y: sz.height / 2)
            let r = min(sz.width, sz.height) / 2 - 1

            // Outer anodized disc
            let disc = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            context.fill(disc, with: .color(Color(hex: "#1C1C21")))
            context.stroke(disc, with: .color(Color(hex: "#52525E")), lineWidth: 1.4)

            // Dashed inner track groove
            let grooveR = r * 0.81
            let groove = Path(ellipseIn: CGRect(x: center.x - grooveR, y: center.y - grooveR, width: grooveR * 2, height: grooveR * 2))
            context.stroke(groove, with: .color(Color(hex: "#34343D")), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

            // 3 machined triangular cutouts (120° apart)
            for i in 0..<3 {
                let baseDeg = Double(i) * 120.0 - 90.0
                let outerRad = baseDeg * .pi / 180.0
                let leftRad = (baseDeg - 22.0) * .pi / 180.0
                let rightRad = (baseDeg + 22.0) * .pi / 180.0

                var cutout = Path()
                cutout.move(to: CGPoint(
                    x: center.x + CGFloat(cos(outerRad)) * r * 0.78,
                    y: center.y + CGFloat(sin(outerRad)) * r * 0.78
                ))
                cutout.addLine(to: CGPoint(
                    x: center.x + CGFloat(cos(rightRad)) * r * 0.36,
                    y: center.y + CGFloat(sin(rightRad)) * r * 0.36
                ))
                cutout.addLine(to: CGPoint(
                    x: center.x + CGFloat(cos(leftRad)) * r * 0.36,
                    y: center.y + CGFloat(sin(leftRad)) * r * 0.36
                ))
                cutout.closeSubpath()

                context.fill(cutout, with: .color(Color(hex: "#0B0B0D")))
                context.stroke(cutout, with: .color(Color(hex: "#626270")), lineWidth: 0.9)
            }

            // Signal orange rotational index notch at 12 o'clock
            let notchRect = CGRect(x: center.x - 1.6, y: center.y - r + 2.5, width: 3.2, height: 4.8)
            context.fill(Path(roundedRect: notchRect, cornerRadius: 1), with: .color(AppTheme.signalOrange))

            // Center spindle hub
            let hubR = r * 0.26
            let hub = Path(ellipseIn: CGRect(x: center.x - hubR, y: center.y - hubR, width: hubR * 2, height: hubR * 2))
            context.fill(hub, with: .color(Color(hex: "#2D2D35")))
            context.stroke(hub, with: .color(Color(hex: "#686876")), lineWidth: 1)

            // Orange core pin
            let pinR = r * 0.105
            let pin = Path(ellipseIn: CGRect(x: center.x - pinR, y: center.y - pinR, width: pinR * 2, height: pinR * 2))
            context.fill(pin, with: .color(AppTheme.signalOrange))
        }
    }
}

/// Playful 1-bit OP-1 style vector Meeting Pony mascot for the OLED screen.
struct VectorPonyMascot: View {
    let isTrotting: Bool

    var body: some View {
        if isTrotting {
            TimelineView(.animation(minimumInterval: 0.24)) { context in
                let step = Int(context.date.timeIntervalSinceReferenceDate / 0.24) % 2
                ponyDrawing(step: step)
                    .transaction { $0.animation = nil }
            }
            .frame(width: 34, height: 22)
        } else {
            ponyDrawing(step: 0)
                .frame(width: 34, height: 22)
        }
    }

    private func ponyDrawing(step: Int) -> some View {
        Canvas { context, size in
            let sx = size.width / 32.0
            let sy = size.height / 20.0
            let yOff: CGFloat = (isTrotting && step == 1) ? -1.4 : 0

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * sx, y: (y + yOff) * sy)
            }

            var outline = Path()
            // Body, neck, snout
            outline.move(to: pt(7, 11))
            outline.addLine(to: pt(19, 11))
            outline.addLine(to: pt(23, 6))
            outline.addLine(to: pt(26.5, 6))
            outline.addLine(to: pt(27.5, 8.2))
            outline.addLine(to: pt(24, 9.2))
            outline.addLine(to: pt(22, 12))

            // Front legs
            if isTrotting && step == 1 {
                outline.move(to: pt(22, 12)); outline.addLine(to: pt(24, 16.5))
                outline.move(to: pt(19, 12)); outline.addLine(to: pt(18, 17))
                outline.move(to: pt(10, 12)); outline.addLine(to: pt(11.5, 16.5))
                outline.move(to: pt(7, 12)); outline.addLine(to: pt(4.5, 16.5))
            } else {
                outline.move(to: pt(22, 12)); outline.addLine(to: pt(22, 17))
                outline.move(to: pt(19, 12)); outline.addLine(to: pt(19, 17))
                outline.move(to: pt(10, 12)); outline.addLine(to: pt(10, 17))
                outline.move(to: pt(7, 12)); outline.addLine(to: pt(5.5, 17))
            }

            // Tail
            outline.move(to: pt(7, 11))
            outline.addLine(to: pt(3.8, isTrotting && step == 1 ? 8.2 : 9.2))

            context.stroke(
                outline,
                with: .color(AppTheme.oledInk.opacity(0.92)),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .square, lineJoin: .miter)
            )

            // Signal orange eye pixel
            let eye = CGRect(x: 23.6 * sx, y: (6.7 + yOff) * sy, width: 1.6 * sx, height: 1.6 * sy)
            context.fill(Path(eye), with: .color(AppTheme.signalOrange))
        }
        .accessibilityHidden(true)
    }
}

/// Recessed OLED surface background (keeps `RecordingCover` symbol for any external references).
struct RecordingCover: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(AppTheme.oledBg(colorScheme))
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
        }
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

/// Dual-channel 12-segment hardware LED VU meter (CALL + MIC) observing only `LiveMeters`.
struct DualChannelVUMeter: View {
    @ObservedObject var meters: LiveMeters
    let isLive: Bool
    let isPaused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            channelRow(label: "CALL", level: isLive && !isPaused ? boosted(meters.remoteLevel) : 0)
            channelRow(label: "MIC", level: isLive && !isPaused ? boosted(meters.micLevel) : 0)
        }
        .accessibilityHidden(true)
    }

    private func channelRow(label: String, level: Float) -> some View {
        let segCount = 12
        let lit = Int((level * Float(segCount)).rounded())
        return HStack(spacing: 6) {
            Text(label)
                .font(AppTheme.monoLabel(8, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(AppTheme.oledDim)
                .frame(width: 26, alignment: .leading)

            HStack(spacing: 2) {
                ForEach(0..<segCount, id: \.self) { idx in
                    let isLit = idx < lit
                    RoundedRectangle(cornerRadius: 1)
                        .fill(isLit ? segmentColor(idx) : Color(hex: "#1E1E24"))
                        .frame(height: 5.5)
                }
            }
        }
    }

    private func segmentColor(_ idx: Int) -> Color {
        if idx >= 10 { return AppTheme.signalOrange }
        if idx >= 7 { return AppTheme.encoderOchre }
        return AppTheme.encoderMint
    }

    private func boosted(_ raw: Float) -> Float {
        guard raw > 0.005 else { return 0 }
        return min(1.0, max(0.08, pow(raw, 0.65) * 1.45))
    }
}

/// Compact hardware-segmented live level bar observing only `LiveMeters`.
struct LiveWaveformBars: View {
    @ObservedObject var meters: LiveMeters
    var barCount: Int = 5
    var maxHeight: CGFloat = 14
    var barWidth: CGFloat = 2.4
    var spacing: CGFloat = 2
    var tint: Color = AppTheme.signalOrange

    var body: some View {
        let samples = sampledLevels
        HStack(alignment: .center, spacing: spacing) {
            ForEach(0..<samples.count, id: \.self) { index in
                let level = samples[index]
                let height = max(3, CGFloat(level) * maxHeight)
                RoundedRectangle(cornerRadius: 1)
                    .fill(tint.opacity(0.48 + 0.52 * Double(level)))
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
            let boosted = min(1.0, max(0.14, pow(peak, 0.72) * 1.35))
            result.append(boosted)
        }
        return result
    }
}

/// Crisp stepped-blink hardware REC LED driven by `TimelineView`.
struct PulsingRecordingDot: View {
    var size: CGFloat = 6.5

    var body: some View {
        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: size, pulsing: true)
    }
}

// MARK: - Speaker Visual Indicators

/// Sharp 4px square LED strip for sidebar memory slots (replaces overlapping circle avatars).
struct SpeakerDotCluster: View {
    let speakers: [SpeakerProfile]
    var maxVisible: Int = 5

    var body: some View {
        let visible = Array(speakers.prefix(maxVisible))
        HStack(spacing: 3) {
            ForEach(visible) { speaker in
                RoundedRectangle(cornerRadius: 1)
                    .fill(speaker.color)
                    .frame(width: 5, height: 5)
            }
            if speakers.count > maxVisible {
                Text("+\(speakers.count - maxVisible)")
                    .font(AppTheme.monoLabel(8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 1)
            }
        }
    }
}

// MARK: - Tag Styling

enum TagStyle {
    private static let palette: [Color] = [
        Color(hex: "#FF5500"), // Signal Orange
        Color(hex: "#2D7FF9"), // Cobalt Blue
        Color(hex: "#D99B00"), // Ochre
        Color(hex: "#16A34A"), // Mint
        Color(hex: "#06B6D4"), // Cyan
        Color(hex: "#8E8E98"), // Anodized Grey
        Color(hex: "#F97316"), // Amber
        Color(hex: "#A855F7")  // Violet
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

// MARK: - Floating Hardware OLED Toast Banner

struct ToastMessage: Equatable, Identifiable {
    let id = UUID()
    let icon: String
    let text: String
    var actionTitle: String? = nil
}

struct ToastPill: View {
    let toast: ToastMessage
    var onAction: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 9) {
            HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5.5)
            Text(toast.text.uppercased())
                .font(AppTheme.monoLabel(10.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(AppTheme.oledInk)

            if let actionTitle = toast.actionTitle, let onAction {
                Button(actionTitle.uppercased()) {
                    onAction()
                }
                .buttonStyle(.plain)
                .font(AppTheme.monoLabel(10, weight: .bold))
                .foregroundStyle(AppTheme.signalOrange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(AppTheme.signalOrange.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background(AppTheme.oledBg(colorScheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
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
                title = paused ? "PAUSED TAPE" : "ACTIVE TAPE"
            } else if calendar.isDateInToday(meeting.createdAt) {
                key = "1-today"
                title = "TODAY"
            } else if calendar.isDateInYesterday(meeting.createdAt) {
                key = "2-yesterday"
                title = "YESTERDAY"
            } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: now),
                      meeting.createdAt >= weekAgo {
                key = "3-week"
                title = "PREVIOUS 7 DAYS"
            } else {
                let comps = calendar.dateComponents([.year, .month], from: meeting.createdAt)
                let y = comps.year ?? 0
                let m = comps.month ?? 0
                key = String(format: "4-%04d-%02d", 9999 - y, 99 - m)
                title = meeting.createdAt.formatted(.dateTime.month(.wide).year()).uppercased()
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
