import AppKit
import SwiftUI

/// Shows the call prompt at the top right of the screen, above full-screen apps, without taking
/// the keyboard from the call.
@MainActor
final class CallPromptPresenter: CallPromptPresenting {
    private var panel: CallPromptPanel?

    func show(_ card: CallPromptCard, onAnswer: @escaping @MainActor (CallPromptAnswer) -> Void) {
        let isNew = panel?.isVisible != true
        let panel = panel ?? CallPromptPanel()
        self.panel = panel
        panel.setContent(CallPromptView(card: card, onAnswer: onAnswer))
        // The screen with the active window, which is usually the call's. A visible prompt stays where it is.
        if let frame = ((isNew ? nil : panel.screen) ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 12, y: frame.maxY - panel.frame.height - 12))
        }
        panel.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: [card.title, card.detail].compactMap { $0 }.joined(separator: " "),
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// Ordered out, not closed: closing could count as closing the app's last window.
    func hide() {
        panel?.orderOut(nil)
    }
}

final class CallPromptPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        // Also shown while Meeting Pony itself is hidden.
        canHide = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow
        appearance = NSAppearance(named: .darkAqua)
        title = "Call prompt"
    }

    /// Its buttons work without keyboard focus, so typing always stays in the call.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setContent(_ view: CallPromptView) {
        let host = FirstClickHostingView(rootView: view)
        let size = host.fittingSize
        host.sizingOptions = []
        contentView = host
        setContentSize(size)
    }
}

/// The panel is never the key window, so every click on it is a "first" click.
private final class FirstClickHostingView: NSHostingView<CallPromptView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct CallPromptView: View {
    let card: CallPromptCard
    let onAnswer: @MainActor (CallPromptAnswer) -> Void

    private var header: String {
        switch card.kind {
        case .record: return "MICROPHONE IN USE"
        case .callEnded: return "CALL ENDED?"
        case .notStarted: return "NOT RECORDING"
        }
    }

    var body: some View {
        DeckModule {
            VStack(alignment: .leading, spacing: 0) {
                DeckModuleHeader(title: header, active: true, leading: {
                    HardwareLED(color: card.kind == .notStarted ? AppTheme.ledAmber : AppTheme.signalOrange, isOn: true)
                        .accessibilityHidden(true)
                })
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(card.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AppTheme.ink)
                        if let detail = card.detail {
                            Text(detail)
                                .font(.system(size: 11.5))
                                .foregroundStyle(AppTheme.inkSecondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 7) {
                        if let accept = card.accept {
                            key(accept, label: accept == "Record" ? "Record this call" : "Stop recording",
                                variant: .orange) { onAnswer(.accept) }
                        }
                        key(card.decline, label: card.decline) { onAnswer(.decline) }
                        Spacer(minLength: 0)
                    }
                    if let silence = card.silence {
                        Button { onAnswer(.silence) } label: {
                            Text(silence)
                                .font(.system(size: 11))
                                .foregroundStyle(AppTheme.inkSecondary)
                                .underline()
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Turn this back on in File → Silenced Apps")
                        .accessibilityLabel(silence)
                        .accessibilityHint("You can undo this in the File menu, under Silenced Apps.")
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 330)
        .preferredColorScheme(.dark)
    }

    private func key(_ title: String, label: String, variant: HardwareKeyButtonStyle.Variant = .standard,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppTheme.monoLabel(10.5, weight: .bold))
                .foregroundStyle(variant == .orange ? Color.white : AppTheme.ink)
                .padding(.horizontal, 12)
                .frame(height: 26)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: variant))
        .accessibilityLabel(label)
    }
}

/// The settings for call prompts, shared by the File menu and the audio source menu.
struct CallPromptMenuItems: View {
    @ObservedObject var controller: MeetingController

    var body: some View {
        Toggle("Offer to Record Calls", isOn: $controller.offersToRecordCalls)
        Menu("Silenced Apps") {
            ForEach(controller.silencedCallApps, id: \.id) { app in
                Button("Ask for \(app.name) Again") { controller.unsilenceCallApp(app) }
            }
        }
        .disabled(controller.silencedCallApps.isEmpty)
    }
}
