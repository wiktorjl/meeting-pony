import AppKit
import SwiftUI

// MARK: - Micro-Deck Companion Design Tokens (Matte Graphite + Anodized Orange + Mint LED)

enum AppTheme {
    // MARK: Signal & LED Accents (harmonized with the Talkback Pony headset icon)
    static let signalOrange = Color(hex: "#FF6A1A")
    static let signalOrangeTop = Color(hex: "#FF7B2F")
    static let signalOrangeBottom = Color(hex: "#DF4B04")
    static let signalOrangeBorder = Color(hex: "#7D2900")
    static let brandAccent = signalOrange
    static let recordingRed = signalOrange

    static let ledMint = Color(hex: "#40D97B")
    static let ledAmber = Color(hex: "#FFAB38")
    static let ledBlue = Color(hex: "#6EB0FF")
    static let ledViolet = Color(hex: "#B88AFF")

    // MARK: Molded Matte Graphite Chassis & Recessed Wells
    static let windowBackdrop = Color(hex: "#101216")
    static let moduleTop = Color(hex: "#2C2F37")
    static let moduleBottom = Color(hex: "#1F2127")
    static let moduleBarTop = Color(hex: "#363A44")
    static let moduleBarBottom = Color(hex: "#272A32")
    static let moduleBorder = Color(hex: "#101216")
    static let moduleHighlight = Color.white.opacity(0.13)
    static let moduleInnerShadow = Color.black.opacity(0.45)

    static let surfacePrimary = Color(hex: "#16181D")
    static let surfaceRail = Color(hex: "#121419")
    static let wellFill = Color(hex: "#0D0F13")
    static let wellBorderDark = Color(hex: "#07080B")
    static let wellBorderLight = Color(hex: "#383D4A")

    // MARK: Recessed OLED Display
    static let oledTop = Color(hex: "#0A0B0E")
    static let oledBottom = Color(hex: "#111318")
    static let oledBorderDark = Color(hex: "#060709")
    static let oledBorderLight = Color(hex: "#3F4450")
    static let oledInk = Color(hex: "#F5F4F0")
    static let oledDim = Color(hex: "#8E95A3")

    // MARK: Hardware Keycap Surfaces
    static let keyTop = Color(hex: "#3D414C")
    static let keyBottom = Color(hex: "#2A2D35")
    static let keyHoverTop = Color(hex: "#464B58")
    static let keyHoverBottom = Color(hex: "#31353F")
    static let keyPressedTop = Color(hex: "#22252C")
    static let keyPressedBottom = Color(hex: "#2A2E36")
    static let keyBorder = Color(hex: "#111318")
    static let keyHighlight = Color.white.opacity(0.18)

    // MARK: Structural Lines & Row States
    static let seam = Color(hex: "#111318")
    static let hairline = Color(hex: "#292D36")
    static let hairlineSoft = Color(hex: "#20232B")
    static let hoverRow = Color(hex: "#1D2027")
    static let selectedRow = Color(hex: "#242831")
    static let selectedTint = signalOrange.opacity(0.16)

    // MARK: Ink Hierarchy
    static let ink = Color(hex: "#ECEEF2")
    static let inkSecondary = Color(hex: "#B0B7C5")
    static let inkTertiary = Color(hex: "#717887")

    // MARK: Backwards-Compatible Accessors (ColorScheme-agnostic dark graphite hardware)
    static func chassis(_ scheme: ColorScheme) -> Color { surfacePrimary }
    static func chassisAlt(_ scheme: ColorScheme) -> Color { surfaceRail }
    static func well(_ scheme: ColorScheme) -> Color { wellFill }
    static func keyFill(_ scheme: ColorScheme) -> Color { keyBottom }
    static func keyHoverFill(_ scheme: ColorScheme) -> Color { keyHoverBottom }
    static func keyBorder(_ scheme: ColorScheme) -> Color { hairline }
    static func keyShadow(_ scheme: ColorScheme) -> Color { seam }
    static func keyBevel(_ scheme: ColorScheme) -> Color { keyHighlight }
    static func hairline(_ scheme: ColorScheme) -> Color { hairline }
    static func hairlineSoft(_ scheme: ColorScheme) -> Color { hairlineSoft }
    static func hoverFill(_ scheme: ColorScheme) -> Color { hoverRow }
    static func selectedRowFill(_ scheme: ColorScheme) -> Color { selectedRow }
    static func selectedChipFill(_ scheme: ColorScheme) -> Color { selectedTint }
    static func ink(_ scheme: ColorScheme) -> Color { ink }
    static func inkSecondary(_ scheme: ColorScheme) -> Color { inkSecondary }
    static func inkTertiary(_ scheme: ColorScheme) -> Color { inkTertiary }
    static func oledBg(_ scheme: ColorScheme) -> Color { oledTop }
    static func oledBorder(_ scheme: ColorScheme) -> Color { oledBorderLight }
    static func sourceLink(_ scheme: ColorScheme) -> Color { ledBlue }
    static func caution(_ scheme: ColorScheme) -> Color { ledAmber }
    static let encoderMint = ledMint
    static let encoderBlue = ledBlue
    static let encoderOchre = ledAmber
    static let encoderGrey = inkTertiary

    // MARK: Typography
    static func monoLabel(_ size: CGFloat = 10, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

// MARK: - Skeuomorphic Micro-Deck Surfaces

/// Molded dark-graphite Winamp module container with crisp 1px top/left highlight and recessed rim.
struct DeckModule<Content: View>: View {
    var cornerRadius: CGFloat = 7
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background(
                LinearGradient(
                    colors: [AppTheme.moduleTop, AppTheme.moduleBottom],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [AppTheme.moduleHighlight, Color.clear, AppTheme.moduleInnerShadow],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                    .padding(1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(AppTheme.moduleBorder, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

/// Brushed dark-steel Winamp module title strip with subtle top specular highlight and bottom seam.
struct DeckModuleHeader<Leading: View, Trailing: View>: View {
    let title: String
    var height: CGFloat = 24
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    init(
        title: String,
        height: CGFloat = 24,
        @ViewBuilder leading: () -> Leading = { EmptyView() },
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.height = height
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            leading
            Text(title)
                .font(AppTheme.monoLabel(9, weight: .bold))
                .tracking(1.1)
                .foregroundStyle(Color(hex: "#A9B1BF"))
                .lineLimit(1)
            Spacer(minLength: 4)
            trailing
        }
        .padding(.horizontal, 9)
        .frame(height: height)
        .background(
            LinearGradient(
                colors: [AppTheme.moduleBarTop, AppTheme.moduleBarBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.11)).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.seam).frame(height: 1)
        }
    }
}

/// Recessed OLED display glass well (inset dark rim + subtle bottom/right specular catchlight).
struct RecessedOLEDWell<Content: View>: View {
    var cornerRadius: CGFloat = 4.5
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background(
                LinearGradient(
                    colors: [AppTheme.oledTop, AppTheme.oledBottom],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [AppTheme.oledBorderDark, AppTheme.oledBorderDark, AppTheme.oledBorderLight],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: .black.opacity(0.45), radius: 1, y: 1)
    }
}

/// Recessed dark well for inputs, search bars, and cards.
struct RecessedWellBackground: ViewModifier {
    var cornerRadius: CGFloat = 4
    var accentBorder: Color? = nil

    func body(content: Content) -> some View {
        content
            .background(AppTheme.wellFill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        accentBorder ?? AppTheme.wellBorderLight.opacity(0.65),
                        lineWidth: accentBorder != nil ? 1.25 : 1
                    )
            )
    }
}

extension View {
    func recessedWell(cornerRadius: CGFloat = 4, accentBorder: Color? = nil) -> some View {
        modifier(RecessedWellBackground(cornerRadius: cornerRadius, accentBorder: accentBorder))
    }
}

// MARK: - Tactile Hardware Controls

/// Pinhole glowing hardware LED indicator with optional stepped pulse.
struct HardwareLED: View {
    let color: Color
    var isOn: Bool = true
    var size: CGFloat = 5.5
    var pulsing: Bool = false

    var body: some View {
        if pulsing && isOn {
            TimelineView(.animation(minimumInterval: 1.0 / 12.0)) { context in
                let phase = Int(context.date.timeIntervalSinceReferenceDate * 1.8) % 2
                ledDot(lit: phase == 0)
                    .transaction { $0.animation = nil }
            }
            .frame(width: size, height: size)
        } else {
            ledDot(lit: isOn)
                .frame(width: size, height: size)
        }
    }

    private func ledDot(lit: Bool) -> some View {
        Circle()
            .fill(lit ? color : Color(hex: "#383D47"))
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .strokeBorder(Color.black.opacity(0.45), lineWidth: 0.5)
            )
            .shadow(color: lit ? color.opacity(0.85) : .clear, radius: lit ? 3.2 : 0)
    }
}

/// Tactile beveled Winamp/Micro-Deck keycap button style.
struct HardwareKeyButtonStyle: ButtonStyle {
    enum Variant {
        case standard
        case orange
        case active
        case activeMint
    }

    var variant: Variant = .standard
    var cornerRadius: CGFloat = 4
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillGradient(pressed: pressed))
            )
            .overlay(alignment: .top) {
                if !pressed {
                    Rectangle()
                        .fill(topHighlight)
                        .frame(height: 1)
                        .padding(.horizontal, max(2, cornerRadius - 1))
                        .padding(.top, 1)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .shadow(
                color: pressed ? .clear : Color.black.opacity(0.55),
                radius: 0,
                x: 0,
                y: pressed ? 0 : 1
            )
            .offset(y: pressed ? 0.5 : 0)
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.08), value: isHovered)
    }

    private func fillGradient(pressed: Bool) -> LinearGradient {
        switch variant {
        case .orange:
            if pressed {
                return LinearGradient(colors: [AppTheme.signalOrangeBottom, AppTheme.signalOrange], startPoint: .top, endPoint: .bottom)
            }
            let top = isHovered ? Color(hex: "#FF873D") : AppTheme.signalOrangeTop
            return LinearGradient(colors: [top, AppTheme.signalOrangeBottom], startPoint: .top, endPoint: .bottom)
        case .active:
            let top = pressed ? Color(hex: "#29221E") : (isHovered ? Color(hex: "#392C25") : Color(hex: "#322722"))
            let bot = pressed ? Color(hex: "#302722") : Color(hex: "#251E1B")
            return LinearGradient(colors: [top, bot], startPoint: .top, endPoint: .bottom)
        case .activeMint:
            let top = pressed ? Color(hex: "#1E2B23") : (isHovered ? Color(hex: "#283B30") : Color(hex: "#23342A"))
            let bot = pressed ? Color(hex: "#24352B") : Color(hex: "#1B2820")
            return LinearGradient(colors: [top, bot], startPoint: .top, endPoint: .bottom)
        case .standard:
            if pressed {
                return LinearGradient(colors: [AppTheme.keyPressedTop, AppTheme.keyPressedBottom], startPoint: .top, endPoint: .bottom)
            }
            return LinearGradient(
                colors: [isHovered ? AppTheme.keyHoverTop : AppTheme.keyTop,
                         isHovered ? AppTheme.keyHoverBottom : AppTheme.keyBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var borderColor: Color {
        switch variant {
        case .orange: return AppTheme.signalOrangeBorder
        case .active: return AppTheme.signalOrange.opacity(0.9)
        case .activeMint: return AppTheme.ledMint.opacity(0.65)
        case .standard: return AppTheme.keyBorder
        }
    }

    private var topHighlight: Color {
        switch variant {
        case .orange: return Color.white.opacity(0.32)
        case .active: return AppTheme.signalOrange.opacity(0.28)
        case .activeMint: return AppTheme.ledMint.opacity(0.24)
        case .standard: return AppTheme.keyHighlight
        }
    }
}

/// Compact beveled segmented hardware switch.
struct HardwareRockerSwitch<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let label: String
        var badge: String? = nil
        var id: Value { value }
    }

    @Binding var selection: Value
    let options: [Option]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let active = selection == option.value
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        selection = option.value
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(option.label)
                            .font(AppTheme.monoLabel(9, weight: .bold))
                            .tracking(0.7)
                        if let badge = option.badge {
                            Text(badge)
                                .font(AppTheme.monoLabel(8, weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(
                                    active ? AppTheme.signalOrange.opacity(0.24) : AppTheme.hairline,
                                    in: RoundedRectangle(cornerRadius: 2)
                                )
                                .foregroundStyle(active ? AppTheme.signalOrange : AppTheme.inkSecondary)
                        }
                    }
                    .foregroundStyle(active ? AppTheme.ink : AppTheme.inkTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4.5)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(
                                active
                                    ? LinearGradient(colors: [AppTheme.keyTop, AppTheme.keyBottom], startPoint: .top, endPoint: .bottom)
                                    : LinearGradient(colors: [.clear, .clear], startPoint: .top, endPoint: .bottom)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(active ? AppTheme.signalOrange.opacity(0.65) : .clear, lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .recessedWell(cornerRadius: 4.5)
    }
}

// MARK: - Live Spectrum Analyzer & Waveform Bars (20 Hz Isolated)

/// Winamp-style mini green → amber → orange spectrum analyzer observing only `LiveMeters`.
struct LiveSpectrumBars: View {
    @ObservedObject var meters: LiveMeters
    let isActive: Bool
    var barCount: Int = 9
    var maxHeight: CGFloat = 18
    var barWidth: CGFloat = 2.8
    var spacing: CGFloat = 2

    var body: some View {
        let levels = sampledLevels
        HStack(alignment: .bottom, spacing: spacing) {
            ForEach(0..<levels.count, id: \.self) { index in
                let level = isActive ? levels[index] : 0.08
                let height = max(2.5, CGFloat(level) * maxHeight)
                RoundedRectangle(cornerRadius: 0.75)
                    .fill(barColor(level: level, isActive: isActive))
                    .frame(width: barWidth, height: height)
            }
        }
        .frame(
            width: CGFloat(max(1, barCount)) * barWidth + CGFloat(max(0, barCount - 1)) * spacing,
            height: maxHeight,
            alignment: .bottom
        )
        .animation(.easeOut(duration: 0.07), value: levels)
        .accessibilityHidden(true)
    }

    private func barColor(level: Float, isActive: Bool) -> Color {
        guard isActive else { return Color(hex: "#272C36") }
        if level >= 0.82 { return AppTheme.signalOrange }
        if level >= 0.58 { return AppTheme.ledAmber }
        return AppTheme.ledMint
    }

    private var sampledLevels: [Float] {
        let wave = meters.waveform
        guard !wave.isEmpty, barCount > 0 else {
            return Array(repeating: 0.12, count: max(1, barCount))
        }
        let tail = Array(wave.suffix(barCount * 2))
        var result: [Float] = []
        result.reserveCapacity(barCount)
        for i in 0..<barCount {
            let start = (i * tail.count) / barCount
            let end = max(start + 1, ((i + 1) * tail.count) / barCount)
            let slice = tail[start..<min(end, tail.count)]
            let peak = slice.max() ?? 0.06
            let boosted = min(1.0, max(0.10, pow(peak, 0.68) * 1.42))
            result.append(boosted)
        }
        return result
    }
}

/// Compact live waveform bars (kept for LiveListeningCard).
struct LiveWaveformBars: View {
    @ObservedObject var meters: LiveMeters
    var barCount: Int = 7
    var maxHeight: CGFloat = 16
    var barWidth: CGFloat = 2.5
    var spacing: CGFloat = 2
    var tint: Color = AppTheme.signalOrange

    var body: some View {
        LiveSpectrumBars(
            meters: meters,
            isActive: true,
            barCount: barCount,
            maxHeight: maxHeight,
            barWidth: barWidth,
            spacing: spacing
        )
    }
}

/// Playful 1-bit pixel Pony glyph for the OLED idle screen.
struct VectorPonyMascot: View {
    let isTrotting: Bool

    var body: some View {
        if isTrotting {
            TimelineView(.animation(minimumInterval: 0.24)) { context in
                let step = Int(context.date.timeIntervalSinceReferenceDate / 0.24) % 2
                ponyDrawing(step: step)
                    .transaction { $0.animation = nil }
            }
            .frame(width: 30, height: 20)
        } else {
            ponyDrawing(step: 0)
                .frame(width: 30, height: 20)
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
            outline.move(to: pt(7, 11))
            outline.addLine(to: pt(19, 11))
            outline.addLine(to: pt(23, 6))
            outline.addLine(to: pt(26.5, 6))
            outline.addLine(to: pt(27.5, 8.2))
            outline.addLine(to: pt(24, 9.2))
            outline.addLine(to: pt(22, 12))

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

            outline.move(to: pt(7, 11))
            outline.addLine(to: pt(3.8, isTrotting && step == 1 ? 8.2 : 9.2))

            context.stroke(
                outline,
                with: .color(AppTheme.oledInk.opacity(0.88)),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .square, lineJoin: .miter)
            )

            let eye = CGRect(x: 23.6 * sx, y: (6.7 + yOff) * sy, width: 1.8 * sx, height: 1.8 * sy)
            context.fill(Path(eye), with: .color(AppTheme.signalOrange))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Speaker Indicators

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
                    .font(AppTheme.monoLabel(8, weight: .semibold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
        }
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

// MARK: - Floating OLED Toast Pill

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
            HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5.5)
            Text(toast.text)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(AppTheme.oledInk)

            if let actionTitle = toast.actionTitle, let onAction {
                Button(actionTitle) {
                    onAction()
                }
                .buttonStyle(.plain)
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .foregroundStyle(AppTheme.signalOrange)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(AppTheme.signalOrange.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AppTheme.oledTop, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(AppTheme.oledBorderLight, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
    }
}

// MARK: - Native NSWindow Bridge (Mini Call Mode ⇄ Expanded Review Mode + Float on Top)

struct DeckWindowAccessor: NSViewRepresentable {
    let isCompactMode: Bool
    let floatOnTop: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            context.coordinator.attach(to: view.window, isCompact: isCompactMode, floatOnTop: floatOnTop)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.update(window: nsView.window, isCompact: isCompactMode, floatOnTop: floatOnTop)
        }
    }

    final class Coordinator {
        private var configuredWindowID: ObjectIdentifier?
        private var lastCompact: Bool?
        private var savedExpandedSize = NSSize(width: 960, height: 640)
        private var savedCompactSize = NSSize(width: 360, height: 540)

        func attach(to window: NSWindow?, isCompact: Bool, floatOnTop: Bool) {
            guard let window else { return }
            let id = ObjectIdentifier(window)
            if configuredWindowID != id {
                configuredWindowID = id
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.isMovableByWindowBackground = true
                window.backgroundColor = NSColor(red: 0x10 / 255.0, green: 0x12 / 255.0, blue: 0x16 / 255.0, alpha: 1.0)
                window.standardWindowButton(.closeButton)?.superview?.wantsLayer = true
                applyConstraints(window: window, isCompact: isCompact)
                lastCompact = isCompact
            }
            window.level = floatOnTop ? .floating : .normal
        }

        func update(window: NSWindow?, isCompact: Bool, floatOnTop: Bool) {
            guard let window else { return }
            attach(to: window, isCompact: isCompact, floatOnTop: floatOnTop)
            window.level = floatOnTop ? .floating : .normal

            guard lastCompact != isCompact else { return }
            let previousCompact = lastCompact ?? false
            lastCompact = isCompact

            if previousCompact {
                savedCompactSize = window.frame.size
            } else {
                savedExpandedSize = window.frame.size
            }

            applyConstraints(window: window, isCompact: isCompact)

            let targetSize = isCompact ? savedCompactSize : savedExpandedSize
            let oldFrame = window.frame
            // Keep the top-left corner anchored cleanly when switching between Mini and Expanded decks.
            var newOrigin = NSPoint(
                x: oldFrame.origin.x,
                y: oldFrame.maxY - targetSize.height
            )
            if let screen = window.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                newOrigin.x = max(visible.minX + 8, min(newOrigin.x, visible.maxX - targetSize.width - 8))
                newOrigin.y = max(visible.minY + 8, min(newOrigin.y, visible.maxY - targetSize.height - 8))
            }
            let newFrame = NSRect(origin: newOrigin, size: targetSize)
            window.setFrame(newFrame, display: true, animate: true)
        }

        private func applyConstraints(window: NSWindow, isCompact: Bool) {
            if isCompact {
                window.minSize = NSSize(width: 332, height: 420)
                window.maxSize = NSSize(width: 520, height: 1200)
            } else {
                window.minSize = NSSize(width: 720, height: 480)
                window.maxSize = NSSize(width: 4000, height: 3000)
            }
        }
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
                title = paused ? "PAUSED" : "LIVE NOW"
            } else if calendar.isDateInToday(meeting.createdAt) {
                key = "1-today"
                title = "TODAY"
            } else if calendar.isDateInYesterday(meeting.createdAt) {
                key = "2-yesterday"
                title = "YESTERDAY"
            } else if let weekAgo = calendar.date(byAdding: .day, value: -7, to: now),
                      meeting.createdAt >= weekAgo {
                key = "3-week"
                title = "LAST 7 DAYS"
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
        }
        if mins > 0 {
            return secs == 0 ? "\(mins)m" : "\(mins)m \(secs)s"
        }
        return "\(secs)s"
    }

    var deckClockString: String {
        let total = max(0, Int(self))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
