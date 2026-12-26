import Combine
import Foundation

/// What the floating prompt says.
struct CallPromptCard: Equatable {
    enum Kind: Equatable {
        case record(CallApp)
        case callEnded(CallApp)
        /// Recording was accepted in the prompt but couldn't start. The main window, which shows the
        /// error, may be behind the call.
        case notStarted
    }

    var kind: Kind
    var title: String
    var detail: String?
    /// Nil when there is only something to acknowledge.
    var accept: String?
    var decline: String
    var silence: String?

    init(_ prompt: CallDetector.Prompt, captureMode: AudioCaptureMode, isPaused: Bool) {
        switch prompt {
        case .record(let app):
            kind = .record(app)
            title = "\(app.name) is using the microphone. " + (app.isBrowser ? "If you’re on a call, record it?" : "Record this call?")
            if !captureMode.capturesSystemAudio {
                detail = "Your audio source is Microphone Only, so the other side of the call won’t be recorded."
            }
            accept = "Record"
            decline = "Not Now"
            silence = "Don’t Ask for \(app.name)"
        case .callEnded(let app):
            kind = .callEnded(app)
            title = (app.isBrowser ? "\(app.name) stopped using the microphone." : "The call in \(app.name) seems to have ended.")
                + " Stop recording?"
            detail = isPaused ? "The recording is paused." : nil
            accept = "Stop"
            decline = isPaused ? "Keep Paused" : "Keep Recording"
        }
    }

    init(notStarted reason: String) {
        kind = .notStarted
        title = "Recording didn’t start."
        detail = reason
        decline = "OK"
    }
}

enum CallPromptAnswer: Equatable {
    case accept, decline, silence
}

@MainActor
protocol CallPromptPresenting: AnyObject {
    func show(_ card: CallPromptCard, onAnswer: @escaping @MainActor (CallPromptAnswer) -> Void)
    func hide()
}

/// Connects the microphone monitor, the `CallDetector` and the prompt to a controller. It only
/// ever offers: recording starts and stops when the user clicks.
@MainActor
final class CallWatch {
    private weak var controller: MeetingController?
    private let monitor: any MicrophoneUseMonitoring
    private let presenter: any CallPromptPresenting
    private let clock: () -> TimeInterval

    private var detector = CallDetector()
    private var apps: [CallApp] = []
    private var silenced: Set<String> = []
    private var phase = RecordingPhase.idle
    private var captureMode = AudioCaptureMode.systemAndMic
    private var shown: CallPromptCard?
    /// Why a recording accepted in the prompt couldn't start.
    private var failure: String?
    private var isStartingFromPrompt = false
    /// Changes each time watching starts or stops, so late reports are ignored.
    private var session = 0
    private var isWatching = false
    private var nextCheck: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    init(controller: MeetingController, monitor: any MicrophoneUseMonitoring, presenter: any CallPromptPresenting,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.controller = controller
        self.monitor = monitor
        self.presenter = presenter
        self.clock = clock
        // Each publisher sends its current value first, and later ones just before the property changes.
        controller.$phase.sink { [weak self] in self?.phaseChanged(to: $0) }.store(in: &subscriptions)
        controller.$captureMode.sink { [weak self] in
            self?.captureMode = $0
            self?.evaluate()
        }.store(in: &subscriptions)
        controller.$silencedCallApps.sink { [weak self] in
            self?.silenced = Set($0.map(\.id))
            self?.evaluate()
        }.store(in: &subscriptions)
        controller.$offersToRecordCalls.removeDuplicates().sink { [weak self] in self?.setWatching($0) }.store(in: &subscriptions)
    }

    deinit {
        nextCheck?.cancel()
        monitor.stop()
    }

    private func setWatching(_ on: Bool) {
        guard on != isWatching else { return }
        isWatching = on
        session += 1
        guard on else {
            monitor.stop()
            nextCheck?.cancel()
            nextCheck = nil
            detector = CallDetector()
            apps = []
            failure = nil
            isStartingFromPrompt = false
            render(nil)
            return
        }
        let session = session
        monitor.start { [weak self] processes in
            let apps = CallApp.apps(using: processes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.microphoneUseChanged(apps, session: session) }
            }
        }
    }

    private func microphoneUseChanged(_ apps: [CallApp], session: Int) {
        guard session == self.session else { return }
        self.apps = apps
        evaluate()
    }

    private func phaseChanged(to new: RecordingPhase) {
        phase = new
        if new != .idle { failure = nil }
        if new.isRecording { isStartingFromPrompt = false }
        if new == .idle, isStartingFromPrompt {
            isStartingFromPrompt = false
            // The controller sets its error right after returning to idle.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isWatching, self.phase == .idle, let reason = self.controller?.errorBanner else { return }
                    self.failure = reason
                    self.evaluate()
                }
            }
        }
        evaluate()
    }

    private func evaluate() {
        guard isWatching else { return }
        let now = clock()
        let prompt = detector.update(apps: apps, silenced: silenced, recording: .init(phase), now: now)
        render(failure.map(CallPromptCard.init(notStarted:))
            ?? prompt.map { CallPromptCard($0, captureMode: captureMode, isPaused: phase.isPaused) })

        nextCheck?.cancel()
        nextCheck = detector.nextCheck(after: now).map { time in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(time - now + 0.05), clock: .suspending)
                guard !Task.isCancelled else { return }
                // Read again instead of trusting the last report, in case a change wasn't announced.
                self?.monitor.refresh()
            }
        }
    }

    private func render(_ card: CallPromptCard?) {
        guard card != shown else { return }
        shown = card
        if let card {
            presenter.show(card) { [weak self] in self?.answer($0, to: card) }
        } else {
            presenter.hide()
        }
    }

    private func answer(_ answer: CallPromptAnswer, to card: CallPromptCard) {
        guard card == shown, let controller else { return }
        switch card.kind {
        case .notStarted:
            failure = nil
        case .record(let app):
            guard detector.answer(.record(app), accepted: answer == .accept) else { return }
            if answer == .accept {
                isStartingFromPrompt = true
                controller.startLiveConferenceCall()
            } else if answer == .silence {
                controller.silenceCallApp(app)
            }
        case .callEnded(let app):
            guard detector.answer(.callEnded(app), accepted: answer == .accept) else { return }
            if answer == .accept { controller.stopRecording() }
        }
        evaluate()
    }
}
