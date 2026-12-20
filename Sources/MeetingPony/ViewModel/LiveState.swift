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

/// High-frequency meter/clock state, isolated from `MeetingController` so 20 Hz meter updates
/// re-render only the tiny meter views instead of the whole window.
@MainActor
final class LiveMeters: ObservableObject {
    static let waveformLength = 28

    @Published private(set) var remoteLevel: Float = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var waveform: [Float] = Array(repeating: 0.05, count: LiveMeters.waveformLength)
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var demoProgress: Double? = nil

    let remoteAccumulator = LevelAccumulator()
    let micAccumulator = LevelAccumulator()

    private var timer: Timer?
    private var clockStart: TimeInterval?
    private var waitingForRemoteSince: TimeInterval?
    var waitingForRemoteAudio: Bool {
        guard let waitingForRemoteSince else { return false }
        return elapsedSeconds - waitingForRemoteSince >= 15
    }
    /// When false, `elapsedSeconds` is driven externally (e.g. by file playback progress).
    private var wallClockDriven = true

    func start(wallClock: Bool) {
        stop()
        elapsedSeconds = 0
        wallClockDriven = wallClock
        resume()
    }

    func resume() {
        guard timer == nil else { return }
        remoteAccumulator.reset()
        micAccumulator.reset()
        waitingForRemoteSince = elapsedSeconds
        if wallClockDriven { clockStart = ProcessInfo.processInfo.systemUptime - elapsedSeconds }
        let t = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        if let clockStart {
            elapsedSeconds = ProcessInfo.processInfo.systemUptime - clockStart
            self.clockStart = nil
        }
        timer?.invalidate()
        timer = nil
        waitingForRemoteSince = nil
        remoteLevel = 0
        micLevel = 0
        waveform = Array(repeating: 0.05, count: Self.waveformLength)
    }

    private func tick() {
        let r = remoteAccumulator.take()
        let m = micAccumulator.take()
        if r > 0 { waitingForRemoteSince = nil }
        // Fast attack, ~150 ms release
        remoteLevel = r >= remoteLevel ? r : max(r, remoteLevel * 0.6)
        micLevel = m >= micLevel ? m : max(m, micLevel * 0.6)

        var w = waveform
        w.removeFirst()
        w.append(max(0.05, min(1.0, max(remoteLevel, micLevel))))
        waveform = w

        if let start = clockStart {
            elapsedSeconds = ProcessInfo.processInfo.systemUptime - start
        }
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

/// State of the (single) in-flight summary generation. Isolated so streamed tokens only re-render
/// the summary panel.
@MainActor
final class SummaryJob: ObservableObject {
    @Published private(set) var meetingID: UUID?
    @Published private(set) var isRunning = false
    @Published var text = ""
    @Published private(set) var error: String?

    func begin(meetingID: UUID) {
        self.meetingID = meetingID
        isRunning = true
        text = ""
        error = nil
    }

    func finish(error: String?) {
        isRunning = false
        self.error = error
        if error == nil { text = "" }
    }

    func dismissError() {
        error = nil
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
