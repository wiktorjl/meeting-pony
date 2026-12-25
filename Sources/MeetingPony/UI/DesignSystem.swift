import AppKit
import SwiftUI

// MARK: - 90s Winamp / Micro-Deck Design Tokens (Gunmetal Rack + Anodized Orange + Phosphor Mint)

enum AppTheme {
    // MARK: Signal & Phosphor LED Accents (harmonized with Talkback Pony headset icon + Winamp CRT)
    static let signalOrange = Color(hex: "#FF6A1A")
    static let signalOrangeTop = Color(hex: "#FF8238")
    static let signalOrangeBottom = Color(hex: "#D94904")
    static let signalOrangeBorder = Color(hex: "#702400")
    static let activeHighlight = Color(hex: "#FFA263")
    static let brandAccent = signalOrange
    static let recordingRed = signalOrange

    static let ledMint = Color(hex: "#3CE37D")
    static let ledPhosphor = Color(hex: "#52F28D")
    static let ledAmber = Color(hex: "#FFB038")
    static let ledBlue = Color(hex: "#6BB4FF")
    static let ledViolet = Color(hex: "#B88AFF")

    // MARK: Gunmetal Brushed Steel Chassis & 3D Bevels
    static let windowBackdrop = Color(hex: "#0C0E12")
    static let moduleTop = Color(hex: "#30343E")
    static let moduleMid = Color(hex: "#252831")
    static let moduleBottom = Color(hex: "#1C1F26")
    static let moduleBarTop = Color(hex: "#3E4350")
    static let moduleBarBottom = Color(hex: "#272B35")
    static let controlDeckTop = Color(hex: "#282C36")
    static let controlDeckBottom = Color(hex: "#1F222A")
    static let subBarTop = Color(hex: "#232730")
    static let subBarBottom = Color(hex: "#1A1D25")
    static let marqueeWell = Color(hex: "#040608")
    static let moduleBorder = Color(hex: "#090B0E")
    static let bevelHighlightTop = Color.white.opacity(0.20)
    static let bevelHighlightLeft = Color.white.opacity(0.11)
    static let bevelShadowBottom = Color.black.opacity(0.68)
    static let bevelShadowRight = Color.black.opacity(0.45)
    static let moduleHighlight = bevelHighlightTop
    static let moduleInnerShadow = bevelShadowBottom

    // Groove rails for Winamp titlebars
    static let grooveLight = Color(hex: "#5A6173")
    static let grooveDark = Color(hex: "#13161C")
    static let grooveGoldLight = Color(hex: "#C7A66B")
    static let grooveGoldDark = Color(hex: "#4A3A1E")

    static let surfacePrimary = Color(hex: "#15181E")
    static let surfaceRail = Color(hex: "#11141A")
    static let playlistWell = Color(hex: "#0B0D11")
    static let wellFill = Color(hex: "#0C0E13")
    static let wellBorderDark = Color(hex: "#050609")
    static let wellBorderLight = Color(hex: "#3C4251")

    // MARK: Recessed CRT / OLED Display Glass
    static let oledTop = Color(hex: "#07090C")
    static let oledBottom = Color(hex: "#0D1117")
    static let oledBorderDark = Color(hex: "#040507")
    static let oledBorderLight = Color(hex: "#464D5E")
    static let oledInk = Color(hex: "#F2F4F0")
    static let oledGreen = Color(hex: "#52F28D")
    static let oledDim = Color(hex: "#7E8899")

    // MARK: Chiseled Hardware Keycap Surfaces
    static let keyTop = Color(hex: "#424755")
    static let keyBottom = Color(hex: "#282C36")
    static let keyHoverTop = Color(hex: "#4D5364")
    static let keyHoverBottom = Color(hex: "#303541")
    static let keyPressedTop = Color(hex: "#1E2129")
    static let keyPressedBottom = Color(hex: "#2A2E38")
    static let keyBorder = Color(hex: "#0D0F14")
    static let keyHighlight = Color.white.opacity(0.22)

    // MARK: Structural Lines & Row States
    static let seam = Color(hex: "#0B0D12")
    static let seamLight = Color.white.opacity(0.08)
    static let hairline = Color(hex: "#2A2E39")
    static let hairlineSoft = Color(hex: "#1E222B")
    static let hoverRow = Color(hex: "#1B1F28")
    static let selectedRow = Color(hex: "#222938")
    static let selectedTint = signalOrange.opacity(0.15)

    // MARK: Ink Hierarchy
    static let ink = Color(hex: "#ECEFF4")
    static let inkSecondary = Color(hex: "#ABB3C2")
    static let inkTertiary = Color(hex: "#6F7889")

    // MARK: Layout Metrics
    static let subBarHeight: CGFloat = 34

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

// MARK: - Classic 90s Winamp Hardware Surfaces & Dividers

/// Classic 2px etched hardware groove divider (dark shadow line over light metallic catchlight).
struct EtchedSeam: View {
    var axis: Axis = .horizontal

    var body: some View {
        if axis == .horizontal {
            VStack(spacing: 0) {
                Rectangle().fill(AppTheme.seam).frame(height: 1)
                Rectangle().fill(AppTheme.seamLight).frame(height: 1)
            }
            .frame(height: 2)
        } else {
            HStack(spacing: 0) {
                Rectangle().fill(AppTheme.seam).frame(width: 1)
                Rectangle().fill(AppTheme.seamLight).frame(width: 1)
            }
            .frame(width: 2)
        }
    }
}

/// Iconic Winamp 2.x horizontal grooved metallic titlebar rails flanking a centered titleplate.
struct WinampTitleGrooves: View {
    var active: Bool = false
    var stripeCount: Int = 3

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(AppTheme.grooveDark.opacity(0.85))
                .frame(width: 1)
            VStack(spacing: 2) {
                ForEach(0..<stripeCount, id: \.self) { index in
                    let isCenterHighlight = active && index == stripeCount / 2
                    VStack(spacing: 0) {
                        Rectangle()
                            .fill(isCenterHighlight ? AppTheme.signalOrange.opacity(0.82) : AppTheme.grooveLight.opacity(0.68))
                            .frame(height: 1)
                        Rectangle()
                            .fill(isCenterHighlight ? AppTheme.signalOrangeBorder : AppTheme.grooveDark.opacity(0.92))
                            .frame(height: 1)
                    }
                }
            }
            Rectangle()
                .fill(AppTheme.grooveLight.opacity(0.32))
                .frame(width: 1)
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHidden(true)
    }
}

/// Molded dark-gunmetal Winamp module container with crisp 3D chiseled top/left highlight and recessed rim.
struct DeckModule<Content: View>: View {
    var cornerRadius: CGFloat = 4.5
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background(
                LinearGradient(
                    colors: [AppTheme.moduleTop, AppTheme.moduleMid, AppTheme.moduleBottom],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                AppTheme.bevelHighlightTop,
                                AppTheme.bevelHighlightLeft,
                                AppTheme.bevelShadowRight,
                                AppTheme.bevelShadowBottom
                            ],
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

/// Brushed steel Winamp module title strip with classic horizontal groove rails and etched bottom seam.
struct DeckModuleHeader<Leading: View, Trailing: View>: View {
    let title: String
    var height: CGFloat = 24
    var showGrooves: Bool = true
    var active: Bool = false
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    init(
        title: String,
        height: CGFloat = 24,
        showGrooves: Bool = true,
        active: Bool = false,
        @ViewBuilder leading: () -> Leading = { EmptyView() },
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.height = height
        self.showGrooves = showGrooves
        self.active = active
        self.leading = leading()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 6) {
            leading
            Text(title)
                .font(AppTheme.monoLabel(9, weight: .bold))
                .tracking(1.1)
                .foregroundStyle(Color(hex: "#C2CAD8"))
                .shadow(color: .black.opacity(0.8), radius: 0, x: 0, y: 1)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if showGrooves {
                WinampTitleGrooves(active: active, stripeCount: 2)
                    .frame(minWidth: 8)
            } else {
                Spacer(minLength: 4)
            }

            trailing
                .fixedSize(horizontal: true, vertical: false)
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
            Rectangle().fill(Color.white.opacity(0.14)).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.seam).frame(height: 1)
        }
    }
}

/// Consistent metallic sub-toolbar strip (used at top of Left Rail, Transcript, Summary, Ask, and Voices).
struct DeckSubBar<Content: View>: View {
    var height: CGFloat = AppTheme.subBarHeight
    var horizontalPadding: CGFloat = 12
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 7) {
            content
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(
                colors: [AppTheme.subBarTop, AppTheme.subBarBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.seam).frame(height: 1)
        }
    }
}

/// Ultra-subtle CRT / Winamp LCD horizontal scanline overlay (zero view hierarchy overhead).
struct ScanlineOverlay: View {
    var opacity: Double = 0.14
    var step: CGFloat = 2.5

    var body: some View {
        Canvas { context, size in
            var y: CGFloat = 1
            while y < size.height {
                context.fill(
                    Path(CGRect(x: 0, y: y, width: size.width, height: 1)),
                    with: .color(Color.black.opacity(opacity))
                )
                y += step
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Recessed CRT / OLED display glass well (deep inset top/left rim + specular bottom/right steel catchlight + scanlines).
struct RecessedOLEDWell<Content: View>: View {
    var cornerRadius: CGFloat = 3
    var scanlines: Bool = true
    @ViewBuilder let content: Content

    var body: some View {
        content
            .background {
                ZStack {
                    LinearGradient(
                        colors: [AppTheme.oledTop, AppTheme.oledBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    // Subtle top phosphor glass reflection
                    LinearGradient(
                        colors: [AppTheme.ledMint.opacity(0.035), .clear],
                        startPoint: .top,
                        endPoint: .center
                    )
                    if scanlines {
                        ScanlineOverlay(opacity: 0.16, step: 2.5)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Color.black.opacity(0.65))
                    .frame(height: 1)
                    .padding(.horizontal, 1)
                    .padding(.top, 1)
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                AppTheme.oledBorderDark,
                                AppTheme.oledBorderDark,
                                AppTheme.oledBorderLight.opacity(0.7),
                                AppTheme.oledBorderLight
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
    }
}

/// Recessed dark hardware well with sunken 3D bevel (dark top/left, bright catchlight bottom/right).
struct RecessedWellBackground: ViewModifier {
    var cornerRadius: CGFloat = 3
    var accentBorder: Color? = nil
    var fill: Color = AppTheme.wellFill

    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        accentBorder.map {
                            LinearGradient(colors: [$0, $0.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        } ?? LinearGradient(
                            colors: [
                                AppTheme.wellBorderDark,
                                AppTheme.wellBorderDark.opacity(0.9),
                                AppTheme.wellBorderLight.opacity(0.62),
                                AppTheme.wellBorderLight.opacity(0.85)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: accentBorder != nil ? 1.25 : 1
                    )
            )
    }
}

extension View {
    func recessedWell(cornerRadius: CGFloat = 3, accentBorder: Color? = nil, fill: Color = AppTheme.wellFill) -> some View {
        modifier(RecessedWellBackground(cornerRadius: cornerRadius, accentBorder: accentBorder, fill: fill))
    }
}

// MARK: - Classic Winamp LCD Readouts & Scrubber

/// Digital Winamp LCD clock with subtle ghosted `88:88` background digits and phosphor glow.
struct LCDClockReadout: View {
    let text: String
    var fontSize: CGFloat = 20
    var tint: Color = AppTheme.oledInk
    var glowColor: Color = AppTheme.ledMint
    var isLit: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var ghostMask: String {
        String(text.map { $0.isNumber ? "8" : $0 })
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Text(ghostMask)
                .font(AppTheme.monoLabel(fontSize, weight: .bold))
                .foregroundStyle(Color(hex: "#25332C").opacity(0.45))
                .lineLimit(1)
                .accessibilityHidden(true)

            Text(text)
                .font(AppTheme.monoLabel(fontSize, weight: .bold))
                .foregroundStyle(tint)
                .shadow(color: isLit ? glowColor.opacity(0.32) : .clear, radius: 3.5)
                .lineLimit(1)
                .contentTransition(reduceMotion ? .identity : .numericText())
        }
        .fixedSize()
    }
}

/// Tiny recessed Winamp LCD telemetry badge (e.g. `PARAKEET`, `SYS+MIC`, `EN`, `3 SPK`).
struct WinampTelemetryBadge: View {
    let text: String
    var tint: Color = AppTheme.ledMint
    var isLit: Bool = true

    var body: some View {
        Text(text)
            .font(AppTheme.monoLabel(7.5, weight: .bold))
            .tracking(0.5)
            .foregroundStyle(isLit ? tint : AppTheme.oledDim.opacity(0.75))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(Color(hex: "#05070A"), in: RoundedRectangle(cornerRadius: 2))
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(
                        isLit ? tint.opacity(0.35) : AppTheme.oledBorderLight.opacity(0.35),
                        lineWidth: 0.75
                    )
            )
            .lineLimit(1)
            .fixedSize()
    }
}

/// Classic 90s Winamp grooved scrubber track with chiseled metallic slider thumb.
struct WinampProgressSlider: View {
    let progress: Double
    var height: CGFloat = 9

    var body: some View {
        let clamped = CGFloat(min(1, max(0, progress)))
        GeometryReader { geo in
            let thumbW: CGFloat = 14
            let trackW = max(1, geo.size.width)
            let thumbX = clamped * max(0, trackW - thumbW)
            ZStack(alignment: .leading) {
                // Recessed grooved trough
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color(hex: "#090B0F"))
                    .frame(height: 4.5)
                    .overlay(
                        RoundedRectangle(cornerRadius: 1.5)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [AppTheme.wellBorderDark, AppTheme.wellBorderLight.opacity(0.65)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )

                // Phosphor / Signal Orange progress fill
                RoundedRectangle(cornerRadius: 1)
                    .fill(
                        LinearGradient(
                            colors: [AppTheme.ledMint, AppTheme.ledAmber, AppTheme.signalOrange],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(2, thumbX + thumbW * 0.5), height: 2.5)
                    .padding(.leading, 1)

                // Beveled metallic slider thumb with vertical grip notches
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "#586070"), Color(hex: "#303540")],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: thumbW, height: height)
                    .overlay(
                        HStack(spacing: 2) {
                            Rectangle().fill(Color.black.opacity(0.55)).frame(width: 1, height: height - 4)
                            Rectangle().fill(AppTheme.signalOrange).frame(width: 1.5, height: height - 3)
                            Rectangle().fill(Color.black.opacity(0.55)).frame(width: 1, height: height - 4)
                        }
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 1.5)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.32), Color.black.opacity(0.75)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.8
                            )
                    )
                    .offset(x: thumbX)
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Tactile Hardware Controls

/// Pinhole glowing hardware LED indicator with subtle bezel housing and optional stepped pulse.
struct HardwareLED: View {
    let color: Color
    var isOn: Bool = true
    var size: CGFloat = 5.5
    var pulsing: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if pulsing && isOn && !reduceMotion {
            TimelineView(.periodic(from: .now, by: 1.0 / 1.8)) { context in
                let phase = Int(context.date.timeIntervalSinceReferenceDate * 1.8) % 2
                ledDot(lit: true, dimmed: phase == 1)
                    .transaction { $0.animation = nil }
            }
            .frame(width: size, height: size)
        } else {
            ledDot(lit: isOn, dimmed: false)
                .frame(width: size, height: size)
        }
    }

    private func ledDot(lit: Bool, dimmed: Bool) -> some View {
        let activeFill: RadialGradient = {
            if !lit {
                return RadialGradient(
                    colors: [Color(hex: "#464C59"), Color(hex: "#282C35")],
                    center: UnitPoint(x: 0.35, y: 0.3),
                    startRadius: 0,
                    endRadius: size * 0.7
                )
            }
            if dimmed {
                return RadialGradient(
                    colors: [color.opacity(0.68), color.opacity(0.36)],
                    center: UnitPoint(x: 0.35, y: 0.3),
                    startRadius: 0,
                    endRadius: size * 0.7
                )
            }
            return RadialGradient(
                colors: [Color.white.opacity(0.85), color, color.opacity(0.8)],
                center: UnitPoint(x: 0.32, y: 0.3),
                startRadius: 0,
                endRadius: size * 0.7
            )
        }()

        return Circle()
            .fill(activeFill)
            .frame(width: size, height: size)
            .overlay(
                Circle()
                    .strokeBorder(Color.black.opacity(0.6), lineWidth: 0.6)
            )
            .shadow(color: lit ? color.opacity(dimmed ? 0.35 : 0.9) : .clear, radius: lit ? (dimmed ? 1.8 : 3.5) : 0)
    }
}

/// Tactile 3D chiseled Winamp hardware keycap button style.
struct HardwareKeyButtonStyle: ButtonStyle {
    enum Variant {
        case standard
        case orange
        case active
        case activeMint
    }

    var variant: Variant = .standard
    var cornerRadius: CGFloat = 3
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        let hovered = isHovered && isEnabled
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillGradient(pressed: pressed, hovered: hovered))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: pressed
                                ? [Color.black.opacity(0.65), Color.white.opacity(0.08)]
                                : [topHighlight, topHighlight.opacity(0.45), Color.black.opacity(0.35), Color.black.opacity(0.55)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                    .padding(1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .shadow(
                color: (pressed || !isEnabled) ? .clear : Color.black.opacity(0.6),
                radius: 0,
                x: 0,
                y: pressed ? 0 : 1
            )
            .offset(y: pressed ? 0.5 : 0)
            .opacity(isEnabled ? 1 : 0.42)
            .onHover { isHovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: isHovered)
    }

    private func fillGradient(pressed: Bool, hovered: Bool) -> LinearGradient {
        switch variant {
        case .orange:
            if pressed {
                return LinearGradient(colors: [AppTheme.signalOrangeBottom, AppTheme.signalOrange], startPoint: .top, endPoint: .bottom)
            }
            let top = hovered ? Color(hex: "#FF9048") : AppTheme.signalOrangeTop
            return LinearGradient(colors: [top, AppTheme.signalOrangeBottom], startPoint: .top, endPoint: .bottom)
        case .active:
            let top = pressed ? Color(hex: "#261E19") : (hovered ? Color(hex: "#3B2D25") : Color(hex: "#332620"))
            let bot = pressed ? Color(hex: "#2E241E") : Color(hex: "#221A16")
            return LinearGradient(colors: [top, bot], startPoint: .top, endPoint: .bottom)
        case .activeMint:
            let top = pressed ? Color(hex: "#19261E") : (hovered ? Color(hex: "#263B2F") : Color(hex: "#1F3227"))
            let bot = pressed ? Color(hex: "#203026") : Color(hex: "#17241D")
            return LinearGradient(colors: [top, bot], startPoint: .top, endPoint: .bottom)
        case .standard:
            if pressed {
                return LinearGradient(colors: [AppTheme.keyPressedTop, AppTheme.keyPressedBottom], startPoint: .top, endPoint: .bottom)
            }
            return LinearGradient(
                colors: [hovered ? AppTheme.keyHoverTop : AppTheme.keyTop,
                         hovered ? AppTheme.keyHoverBottom : AppTheme.keyBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var borderColor: Color {
        switch variant {
        case .orange: return AppTheme.signalOrangeBorder
        case .active: return AppTheme.signalOrange.opacity(0.88)
        case .activeMint: return AppTheme.ledMint.opacity(0.68)
        case .standard: return AppTheme.keyBorder
        }
    }

    private var topHighlight: Color {
        switch variant {
        case .orange: return Color.white.opacity(0.38)
        case .active: return AppTheme.signalOrange.opacity(0.35)
        case .activeMint: return AppTheme.ledMint.opacity(0.30)
        case .standard: return AppTheme.keyHighlight
        }
    }
}

/// Compact beveled segmented hardware rocker switch (e.g. TRANSCRIPTS | VOICES bank selector).
struct HardwareRockerSwitch<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let label: String
        var badge: String? = nil
        var id: Value { value }
    }

    @Binding var selection: Value
    let options: [Option]
    var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let active = selection == option.value
                Button {
                    if reduceMotion {
                        selection = option.value
                    } else {
                        withAnimation(.easeOut(duration: 0.12)) {
                            selection = option.value
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: active, size: compact ? 3.5 : 4)
                        Text(option.label)
                            .font(AppTheme.monoLabel(compact ? 8.5 : 9, weight: .bold))
                            .tracking(0.6)
                            .lineLimit(1)
                        if let badge = option.badge {
                            Text(badge)
                                .font(AppTheme.monoLabel(7.5, weight: .bold))
                                .padding(.horizontal, 3.5)
                                .padding(.vertical, 0.5)
                                .background(
                                    active ? AppTheme.signalOrange.opacity(0.24) : AppTheme.hairline,
                                    in: RoundedRectangle(cornerRadius: 2)
                                )
                                .foregroundStyle(active ? AppTheme.signalOrange : AppTheme.inkSecondary)
                        }
                    }
                    .foregroundStyle(active ? AppTheme.ink : AppTheme.inkTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, compact ? 5 : 6)
                    .padding(.vertical, compact ? 3.5 : 4.5)
                    .background(
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(
                                active
                                    ? LinearGradient(colors: [AppTheme.keyTop, AppTheme.keyBottom], startPoint: .top, endPoint: .bottom)
                                    : LinearGradient(colors: [.clear, .clear], startPoint: .top, endPoint: .bottom)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .strokeBorder(active ? AppTheme.signalOrange.opacity(0.6) : .clear, lineWidth: 0.85)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .recessedWell(cornerRadius: 3)
    }
}

/// Hardware toggle switch row with glowing status LED (used in SpeakerEditor and dialogs).
struct HardwareToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    var accentColor: Color = AppTheme.ledMint
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if reduceMotion {
                isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.12)) { isOn.toggle() }
            }
        } label: {
            HStack(spacing: 8) {
                HardwareLED(color: accentColor, isOn: isOn, size: 6)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                Spacer()
                Text(isOn ? "ON" : "OFF")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(isOn ? accentColor : AppTheme.inkTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        isOn ? accentColor.opacity(0.14) : AppTheme.wellFill,
                        in: RoundedRectangle(cornerRadius: 2.5)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 2.5)
                            .strokeBorder(isOn ? accentColor.opacity(0.55) : AppTheme.hairline, lineWidth: 0.85)
                    )
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .recessedWell(cornerRadius: 3.5, accentBorder: isOn ? accentColor.opacity(0.45) : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Unified clickable transcript timestamp jump chip across Summary, Ask, and Speaker History.
struct TranscriptJumpChip: View {
    let time: String
    var speakerLabel: String? = nil
    var speakerColor: Color? = nil
    var needsReview: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Image(systemName: "play.fill")
                    .font(.system(size: 6.5, weight: .bold))
                    .foregroundStyle(isHovered ? AppTheme.signalOrange : AppTheme.ledBlue)

                Text(time)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(isHovered ? AppTheme.ink : AppTheme.ledBlue)
                    .monospacedDigit()

                if let speakerLabel, !speakerLabel.isEmpty {
                    if let speakerColor {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(speakerColor)
                            .frame(width: 4.5, height: 4.5)
                    }
                    Text(speakerLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isHovered ? AppTheme.ink : AppTheme.inkSecondary)
                        .lineLimit(1)
                }

                if needsReview {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                        .accessibilityLabel("Check wording")
                }
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(
                isHovered ? AppTheme.selectedRow : AppTheme.wellFill,
                in: RoundedRectangle(cornerRadius: 3, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(
                        isHovered ? AppTheme.signalOrange.opacity(0.65) : AppTheme.hairline,
                        lineWidth: 0.85
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// Consistent recessed hardware empty-state screen.
struct HardwareEmptyWell: View {
    let title: String
    let message: String
    var ledColor: Color = AppTheme.inkTertiary
    var ledOn: Bool = false

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                HardwareLED(color: ledColor, isOn: ledOn, size: 5)
                Text(title)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.9)
                    .foregroundStyle(AppTheme.ink)
            }
            Text(message)
                .font(.callout)
                .foregroundStyle(AppTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
        .padding(.horizontal, 18)
        .recessedWell(cornerRadius: 4)
    }
}

// MARK: - Live Winamp Segmented LED Spectrum Analyzer & VU Meters (20 Hz Isolated)

/// Classic 90s Winamp stacked-brick LED spectrum analyzer observing only `LiveMeters`.
struct LiveSpectrumBars: View {
    @ObservedObject var meters: LiveMeters
    let isActive: Bool
    var barCount: Int = 9
    var maxHeight: CGFloat = 18
    var barWidth: CGFloat = 3.2
    var spacing: CGFloat = 2
    var showInputSplit: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Maps a normalized 0...1 perceptual level (-58...-8 dBFS) directly to bar height fraction,
    /// avoiding any double-boost curve while preserving a 0.10 idle floor and 1.0 ceiling.
    static func scaledLevel(for peak: Float) -> CGFloat {
        guard peak.isFinite else { return 0.10 }
        return max(0.10, min(1.0, CGFloat(peak)))
    }

    /// Calibrated color zones for -58...-8 dBFS normalized levels:
    /// quiet (<0.55) -> mint, normal speech (0.55..<0.85) -> amber, loud peaks (>=0.85) -> orange.
    static func barColor(for level: CGFloat, isActive: Bool) -> Color {
        guard isActive else { return Color(hex: "#272C36") }
        if level >= 0.85 { return AppTheme.signalOrange }
        if level >= 0.55 { return AppTheme.ledAmber }
        return AppTheme.ledMint
    }

    var body: some View {
        if showInputSplit {
            let splitCount = max(2, barCount / 2)
            let remoteLevels = sampledLevels(from: meters.remoteWaveform, count: splitCount)
            let micLevels = sampledLevels(from: meters.micWaveform, count: splitCount)
            let micSilent = isActive && meters.isMicrophoneSilent

            HStack(alignment: .bottom, spacing: 4) {
                segmentedCluster(levels: remoteLevels, isActive: isActive)
                Rectangle()
                    .fill(micSilent ? AppTheme.ledAmber.opacity(0.75) : AppTheme.oledBorderLight.opacity(0.55))
                    .frame(width: 1, height: maxHeight * 0.78)
                segmentedCluster(levels: micLevels, isActive: isActive, mutedTint: micSilent)
            }
            .frame(height: maxHeight, alignment: .bottom)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: remoteLevels)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: micLevels)
            .accessibilityHidden(true)
        } else {
            let levels = sampledLevels(from: meters.waveform, count: barCount)
            segmentedCluster(levels: levels, isActive: isActive)
                .frame(
                    width: CGFloat(max(1, barCount)) * barWidth + CGFloat(max(0, barCount - 1)) * spacing,
                    height: maxHeight,
                    alignment: .bottom
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.06), value: levels)
                .accessibilityHidden(true)
        }
    }

    /// Renders discrete stacked Winamp LED bricks (green -> amber -> signal orange + crisp white-hot peak cap).
    private func segmentedCluster(levels: [CGFloat], isActive: Bool, mutedTint: Bool = false) -> some View {
        let clusterWidth = CGFloat(max(1, levels.count)) * barWidth + CGFloat(max(0, levels.count - 1)) * spacing
        return Canvas { context, size in
            let segH: CGFloat = 2.0
            let segGap: CGFloat = 1.0
            let strideY = segH + segGap
            let totalSegments = max(3, Int(floor((size.height + segGap) / strideY)))
            let offColor = Color(hex: "#151921")

            for (colIdx, rawLevel) in levels.enumerated() {
                let x = CGFloat(colIdx) * (barWidth + spacing)
                let level = isActive ? rawLevel : 0.0
                let litCount = isActive ? max(1, Int((level * CGFloat(totalSegments)).rounded(.toNearestOrAwayFromZero))) : 0

                for seg in 0..<totalSegments {
                    let y = size.height - CGFloat(seg + 1) * segH - CGFloat(seg) * segGap
                    let rect = CGRect(x: x, y: y, width: barWidth, height: segH)
                    if seg < litCount {
                        let segRatio = CGFloat(seg + 1) / CGFloat(totalSegments)
                        let isPeakBrick = seg == litCount - 1 && litCount >= 3
                        let color: Color
                        if mutedTint {
                            color = AppTheme.ledAmber.opacity(0.45)
                        } else if isPeakBrick && segRatio >= 0.85 {
                            color = Color(hex: "#FFE6C7") // Classic Winamp bright peak cap
                        } else {
                            color = Self.barColor(for: segRatio, isActive: true)
                        }
                        context.fill(Path(rect), with: .color(color))
                    } else {
                        context.fill(Path(rect), with: .color(offColor))
                    }
                }
            }
        }
        .frame(width: clusterWidth, height: maxHeight)
    }

    private func sampledLevels(from wave: [Float], count: Int) -> [CGFloat] {
        let safeCount = max(1, count)
        guard !wave.isEmpty else {
            return Array(repeating: 0.10, count: safeCount)
        }
        let tail = Array(wave.suffix(safeCount * 2))
        var result: [CGFloat] = []
        result.reserveCapacity(safeCount)
        for i in 0..<safeCount {
            let start = (i * tail.count) / safeCount
            let end = max(start + 1, ((i + 1) * tail.count) / safeCount)
            let slice = tail[start..<min(end, tail.count)]
            let peak = slice.max() ?? 0
            result.append(Self.scaledLevel(for: peak))
        }
        return result
    }
}

/// Compact dual-input CALL / MIC segmented LED VU strip for System + Mic mode.
struct DualInputMeterStrip: View {
    @ObservedObject var meters: LiveMeters
    let isActive: Bool
    var compact: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let remoteScaled = isActive ? LiveSpectrumBars.scaledLevel(for: meters.remoteLevel) : 0
        let micScaled = isActive ? LiveSpectrumBars.scaledLevel(for: meters.micLevel) : 0
        let micSilent = isActive && meters.isMicrophoneSilent

        Group {
            if compact {
                VStack(alignment: .leading, spacing: 2.5) {
                    meterRow(label: "CALL", level: remoteScaled, active: isActive, warning: false)
                    meterRow(label: "MIC", level: micScaled, active: isActive, warning: micSilent)
                }
                .frame(width: 78)
            } else {
                HStack(spacing: 8) {
                    meterRow(label: "CALL", level: remoteScaled, active: isActive, warning: false)
                    meterRow(label: micSilent ? "MIC · SILENT" : "MIC", level: micScaled, active: isActive, warning: micSilent)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.07), value: remoteScaled)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.07), value: micScaled)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(micSilent ? "Call and microphone meters, microphone silent" : "Call and microphone audio meters")
    }

    private func meterRow(label: String, level: CGFloat, active: Bool, warning: Bool) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(AppTheme.monoLabel(compact ? 7 : 7.5, weight: .bold))
                .foregroundStyle(warning ? AppTheme.ledAmber : AppTheme.oledDim)
                .lineLimit(1)
                .fixedSize()

            Canvas { context, size in
                let segW: CGFloat = compact ? 2.5 : 3.5
                let gap: CGFloat = 1.0
                let count = max(4, Int(floor((size.width + gap) / (segW + gap))))
                let lit = active ? Int((level * CGFloat(count)).rounded(.toNearestOrAwayFromZero)) : 0
                let off = Color(hex: "#181C24")
                for i in 0..<count {
                    let x = CGFloat(i) * (segW + gap)
                    let rect = CGRect(x: x, y: 0, width: segW, height: size.height)
                    if i < lit {
                        let ratio = CGFloat(i + 1) / CGFloat(count)
                        let color = warning
                            ? AppTheme.ledAmber.opacity(0.65)
                            : LiveSpectrumBars.barColor(for: ratio, isActive: active)
                        context.fill(Path(rect), with: .color(color))
                    } else {
                        context.fill(Path(rect), with: .color(off))
                    }
                }
            }
            .frame(height: compact ? 3.5 : 4)
        }
    }
}

/// Compact live waveform bars (kept for LiveListeningCard).
struct LiveWaveformBars: View {
    @ObservedObject var meters: LiveMeters
    var barCount: Int = 7
    var maxHeight: CGFloat = 16
    var barWidth: CGFloat = 2.8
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
    var size: CGSize = CGSize(width: 30, height: 20)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if isTrotting && !reduceMotion {
            TimelineView(.periodic(from: .now, by: 0.24)) { context in
                let step = Int(context.date.timeIntervalSinceReferenceDate / 0.24) % 2
                ponyDrawing(step: step)
                    .transaction { $0.animation = nil }
            }
            .frame(width: size.width, height: size.height)
        } else {
            ponyDrawing(step: 0)
                .frame(width: size.width, height: size.height)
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
                with: .color(AppTheme.oledGreen.opacity(0.9)),
                style: StrokeStyle(lineWidth: max(1.2, 1.5 * sx), lineCap: .square, lineJoin: .miter)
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
        RecessedOLEDWell(cornerRadius: 3.5) {
            HStack(spacing: 8) {
                HardwareLED(color: AppTheme.ledMint, isOn: true, size: 5.5)
                Text(toast.text.uppercased())
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(AppTheme.oledInk)

                if let actionTitle = toast.actionTitle, let onAction {
                    Button {
                        onAction()
                    } label: {
                        Text(actionTitle.uppercased())
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .shadow(color: .black.opacity(0.65), radius: 10, y: 4)
    }
}

// MARK: - Native NSWindow Bridge (Mini Call Mode ⇄ Expanded Review Mode + Float on Top)

struct DeckWindowAccessor: NSViewRepresentable {
    let isCompactMode: Bool
    let floatOnTop: Bool
    let title: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            context.coordinator.attach(to: view.window, isCompact: isCompactMode, floatOnTop: floatOnTop, title: title)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.update(window: nsView.window, isCompact: isCompactMode, floatOnTop: floatOnTop, title: title)
        }
    }

    final class Coordinator {
        private var configuredWindowID: ObjectIdentifier?
        private var lastCompact: Bool?
        private var savedExpandedSize = NSSize(width: 960, height: 640)
        private var savedCompactSize = NSSize(width: 360, height: 540)

        func attach(to window: NSWindow?, isCompact: Bool, floatOnTop: Bool, title: String) {
            guard let window else { return }
            let id = ObjectIdentifier(window)
            if configuredWindowID != id {
                configuredWindowID = id
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .visible
                window.isMovableByWindowBackground = true
                window.backgroundColor = NSColor(red: 0x1A / 255.0, green: 0x1D / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
                applyConstraints(window: window, isCompact: isCompact)
                lastCompact = isCompact
            }
            if window.title != title {
                window.title = title
            }
            window.level = floatOnTop ? .floating : .normal
        }

        func update(window: NSWindow?, isCompact: Bool, floatOnTop: Bool, title: String) {
            guard let window else { return }
            attach(to: window, isCompact: isCompact, floatOnTop: floatOnTop, title: title)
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
            window.setFrame(newFrame, display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        }

        private func applyConstraints(window: NSWindow, isCompact: Bool) {
            if isCompact {
                window.minSize = NSSize(width: 344, height: 420)
                window.maxSize = NSSize(width: 520, height: 1200)
            } else {
                window.minSize = NSSize(width: 820, height: 480)
                window.maxSize = NSSize(width: 4000, height: 3000)
            }
        }
    }
}

// MARK: - Chronological Sidebar Grouping

struct MeetingDateSection: Identifiable {
    enum Period: String, CaseIterable {
        case active = "Live Now"
        case today = "Today"
        case yesterday = "Yesterday"
        case pastWeek = "Past Week"
        case pastMonth = "Past Month"
        case older = "Older"
    }

    let id: Period
    let title: String
    let meetings: [MeetingRecord]

    static func group(_ meetings: [MeetingRecord], activeID: UUID?, paused: Bool = false,
                      activeTitle: String? = nil,
                      now: Date = .now, calendar: Calendar = .current) -> [MeetingDateSection] {
        // Compare whole local days so a recording never moves sections partway through a day.
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: today) ?? yesterday
        let monthAgo = calendar.date(byAdding: .day, value: -30, to: today) ?? weekAgo

        let buckets = Dictionary(grouping: meetings) { meeting -> Period in
            if meeting.id == activeID { return .active }
            if meeting.createdAt >= today { return .today }
            if meeting.createdAt >= yesterday { return .yesterday }
            if meeting.createdAt >= weekAgo { return .pastWeek }
            if meeting.createdAt >= monthAgo { return .pastMonth }
            return .older
        }

        return Period.allCases.compactMap { period in
            guard let items = buckets[period] else { return nil }
            let title = period == .active ? (activeTitle ?? (paused ? "Paused" : period.rawValue)) : period.rawValue
            return MeetingDateSection(id: period, title: title, meetings: items)
        }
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
