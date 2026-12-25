import Foundation
import SwiftUI

/// Thread-safe peak-hold level accumulator written from audio threads (no main-thread hop per buffer).
final class LevelAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Float = 0

    func push(_ level: Float) {
        lock.lock()
        if level > peak { peak = level }
        lock.unlock()
    }

    /// Returns the peak since the previous call and resets it.
    func take() -> Float {
        lock.lock()
        defer { lock.unlock() }
        let p = peak
        peak = 0
        return p
    }

    func reset() {
        lock.lock()
        peak = 0
        lock.unlock()
    }
}

/// Whole-second clock state, updated at 1 Hz so lightweight status views (such as the menu bar)
/// do not redraw at the 20 Hz meter tick rate.
@MainActor
final class LiveClock: ObservableObject {
    @Published private(set) var wholeSeconds: Int = 0

    func update(elapsedSeconds: TimeInterval) {
        let next = max(0, Int(elapsedSeconds))
        if next != wholeSeconds {
            wholeSeconds = next
        }
    }

    func reset() {
        if wholeSeconds != 0 {
            wholeSeconds = 0
        }
    }
}

/// High-frequency meter/clock state, isolated from `MeetingController` so 20 Hz meter updates
/// re-render only the tiny meter views instead of the whole window.
@MainActor
final class LiveMeters: ObservableObject {
    static let waveformLength = 28
    static let silenceThresholdSeconds: TimeInterval = 15

    @Published private(set) var remoteLevel: Float = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var waveform: [Float] = Array(repeating: 0.05, count: LiveMeters.waveformLength)
    @Published private(set) var remoteWaveform: [Float] = Array(repeating: 0.05, count: LiveMeters.waveformLength)
    @Published private(set) var micWaveform: [Float] = Array(repeating: 0.05, count: LiveMeters.waveformLength)
    @Published private(set) var isMicrophoneSilent: Bool = false
    @Published var elapsedSeconds: TimeInterval = 0 {
        didSet {
            clock.update(elapsedSeconds: elapsedSeconds)
        }
    }
    @Published var demoProgress: Double? = nil

    let clock = LiveClock()
    let remoteAccumulator = LevelAccumulator()
    let micAccumulator = LevelAccumulator()

    private var timer: Timer?
    private var clockStart: TimeInterval?
    private var trackRemoteInput = true
    private var trackMicInput = false
    private var waitingForRemoteSince: TimeInterval?
    private var micSilentSince: TimeInterval?

    var waitingForRemoteAudio: Bool {
        guard trackRemoteInput, let waitingForRemoteSince else { return false }
        return elapsedSeconds - waitingForRemoteSince >= Self.silenceThresholdSeconds
    }

    var waitingForMicAudio: Bool { isMicrophoneSilent }

    /// When false, `elapsedSeconds` is driven externally (e.g. by file playback progress).
    private var wallClockDriven = true

    func start(wallClock: Bool, trackRemote: Bool = true, trackMicSilence: Bool = false) {
        stop()
        elapsedSeconds = 0
        wallClockDriven = wallClock
        trackRemoteInput = trackRemote
        trackMicInput = trackMicSilence
        resume(trackMicSilence: trackMicSilence)
    }

    func resume(trackMicSilence: Bool? = nil) {
        guard timer == nil else { return }
        if let trackMicSilence {
            trackMicInput = trackMicSilence
        }
        remoteAccumulator.reset()
        micAccumulator.reset()
        waitingForRemoteSince = trackRemoteInput ? elapsedSeconds : nil
        micSilentSince = trackMicInput ? elapsedSeconds : nil
        setMicrophoneSilent(false)
        if wallClockDriven { clockStart = ProcessInfo.processInfo.systemUptime - elapsedSeconds }
        let t = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func setTrackingInputs(remote: Bool, mic: Bool) {
        trackRemoteInput = remote
        trackMicInput = mic
        if !remote {
            waitingForRemoteSince = nil
        } else if waitingForRemoteSince == nil && timer != nil {
            waitingForRemoteSince = elapsedSeconds
        }
        if !mic {
            micSilentSince = nil
            setMicrophoneSilent(false)
        } else if micSilentSince == nil && timer != nil {
            micSilentSince = elapsedSeconds
        }
    }

    func stop() {
        if let clockStart {
            elapsedSeconds = ProcessInfo.processInfo.systemUptime - clockStart
            self.clockStart = nil
        }
        timer?.invalidate()
        timer = nil
        waitingForRemoteSince = nil
        micSilentSince = nil
        setMicrophoneSilent(false)
        remoteLevel = 0
        micLevel = 0
        let baseline = Array(repeating: Float(0.05), count: Self.waveformLength)
        waveform = baseline
        remoteWaveform = baseline
        micWaveform = baseline
    }

    private func setMicrophoneSilent(_ silent: Bool) {
        if isMicrophoneSilent != silent {
            isMicrophoneSilent = silent
        }
    }

    private func tick() {
        sampleTick()
    }

    /// Processes one meter sample step. Exposed internally so tests can drive ticks deterministically.
    func sampleTick(at explicitElapsed: TimeInterval? = nil) {
        if let explicitElapsed {
            elapsedSeconds = explicitElapsed
        } else if let start = clockStart {
            elapsedSeconds = ProcessInfo.processInfo.systemUptime - start
        }

        let r = remoteAccumulator.take()
        let m = micAccumulator.take()
        if r > 0 { waitingForRemoteSince = nil }

        if trackMicInput {
            if m > 0 {
                micSilentSince = nil
                setMicrophoneSilent(false)
            } else {
                if micSilentSince == nil {
                    micSilentSince = elapsedSeconds
                }
                if let since = micSilentSince,
                   elapsedSeconds - since >= Self.silenceThresholdSeconds {
                    setMicrophoneSilent(true)
                }
            }
        } else {
            micSilentSince = nil
            setMicrophoneSilent(false)
        }

        // Fast attack, ~150 ms release
        remoteLevel = r >= remoteLevel ? r : max(r, remoteLevel * 0.6)
        micLevel = m >= micLevel ? m : max(m, micLevel * 0.6)

        var rw = remoteWaveform
        rw.removeFirst()
        rw.append(max(0.05, min(1.0, remoteLevel)))
        remoteWaveform = rw

        var mw = micWaveform
        mw.removeFirst()
        mw.append(max(0.05, min(1.0, micLevel)))
        micWaveform = mw

        var w = waveform
        w.removeFirst()
        w.append(max(0.05, min(1.0, max(remoteLevel, micLevel))))
        waveform = w
    }
}

/// Live (not-yet-finalized) captions, isolated so ~4 Hz word updates only re-render the live bubbles.
@MainActor
final class LiveCaptions: ObservableObject {
    @Published var items: [VolatileCaption] = []

    func upsert(_ caption: VolatileCaption) {
        if let i = items.firstIndex(where: { $0.id == caption.id }) {
            if items[i] != caption { items[i] = caption }
        } else {
            items.append(caption)
        }
    }

    /// Removes this input's caption if it belongs to `utterance` or an earlier sentence.
    /// Speaker attribution can finish after the next sentence has started: never clear
    /// that sentence or cancel its pending translation.
    func remove(id: String, through utterance: Int) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id && $0.utterance <= utterance }) else { return false }
        items.remove(at: index)
        return true
    }

    func update(id: String, _ body: (inout VolatileCaption) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        var c = items[i]
        body(&c)
        if c != items[i] { items[i] = c }
    }
}

/// Progress and cancellation state for the current evidence search.
@MainActor
final class QAJob: ObservableObject {
    @Published private(set) var meetingID: UUID?
    @Published private(set) var question = ""
    @Published private(set) var isRunning = false
    @Published private(set) var error: String?

    func begin(meetingID: UUID, question: String) {
        self.meetingID = meetingID
        self.question = question
        isRunning = true
        error = nil
    }

    func finish(error: String?) {
        isRunning = false
        self.error = error
        if error == nil {
            question = ""
        }
    }

    func dismissError() {
        error = nil
    }
}

/// Answers about every meeting, kept until the app quits.
@MainActor
final class ArchiveQAJob: ObservableObject {
    @Published private(set) var answers: [ArchiveAnswer] = []
    @Published private(set) var question = ""
    @Published private(set) var isRunning = false
    @Published private(set) var error: String?

    func begin(_ question: String) {
        self.question = question
        isRunning = true
        error = nil
    }

    func finish(_ answer: ArchiveAnswer) {
        answers.append(answer)
        question = ""
        isRunning = false
    }

    func fail(_ message: String?) {
        isRunning = false
        error = message
        if message == nil { question = "" }
    }

    func dismissError() { error = nil }

    func clear() {
        answers.removeAll()
        error = nil
    }

    /// Quotes from a deleted meeting go with it.
    func forget(meetings ids: Set<UUID>) {
        answers = answers.compactMap { answer in
            guard answer.groups.contains(where: { ids.contains($0.meetingID) }) else { return answer }
            let rest = answer.groups.filter { !ids.contains($0.meetingID) }
            guard !rest.isEmpty else { return nil }
            var copy = answer
            copy.groups = rest
            return copy
        }
    }
}

/// Menu commands that act on the window: its tab, keyboard focus and toasts.
enum DeckCommand {
    case show(DeckDetailTab)
    case search
    case ask
    case askAll
    case addNote
    case copyMarkdown
    case step(Int)
}
