import AVFoundation
import Foundation

/// The transcript line being played. Changes once per line, so rows can observe it cheaply.
@MainActor
final class ReplayCursor: ObservableObject {
    @Published fileprivate(set) var segmentID: UUID?
}

/// Plays a meeting's saved audio. Position updates stay in this object and only redraw the replay bar.
@MainActor
final class ReplayPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let rates: [Float] = [1, 1.25, 1.5, 2]

    @Published private(set) var meetingID: UUID?
    @Published private(set) var isPlaying = false
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var rate: Float = 1
    let cursor = ReplayCursor()

    private var player: AVAudioPlayer?
    private var timer: Timer?
    /// Line start times in order, for finding the line at a position.
    private var lines: [(start: TimeInterval, id: UUID)] = []

    /// Opens a meeting's audio, keeping the position if it is already open.
    func open(_ meeting: MeetingRecord, url: URL) throws {
        // Refreshed even when already open: a correction can have changed the lines.
        defer { lines = meeting.segments.map { ($0.startTime, $0.id) }.sorted { $0.0 < $1.0 } }
        guard meetingID != meeting.id else { return }
        close()
        let player = try AVAudioPlayer(contentsOf: url)
        player.enableRate = true
        player.rate = rate
        player.delegate = self
        player.prepareToPlay()
        self.player = player
        meetingID = meeting.id
        duration = player.duration
    }

    func close() {
        player?.stop()
        player = nil
        stopTimer()
        meetingID = nil
        isPlaying = false
        position = 0
        duration = 0
        lines = []
        cursor.segmentID = nil
    }

    func play() {
        guard let player else { return }
        // Starting again at the end replays from the beginning.
        if position >= duration - 0.05 { seek(to: 0) }
        guard player.play() else { return }
        isPlaying = true
        updateCursor()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        self.timer?.invalidate()
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func pause() {
        player?.pause()
        if let player { position = player.currentTime }
        isPlaying = false
        stopTimer()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        let target = max(0, min(time, duration))
        player.currentTime = target
        position = target
        updateCursor()
    }

    func skip(by seconds: TimeInterval) { seek(to: position + seconds) }

    func cycleRate() {
        let next = (Self.rates.firstIndex(of: rate) ?? 0) + 1
        rate = Self.rates[next % Self.rates.count]
        player?.rate = rate
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finished, !current.isPlaying else { return }
            self.isPlaying = false
            self.position = self.duration
            self.stopTimer()
            self.cursor.segmentID = nil
        }
    }

    private func tick() {
        guard let player, player.isPlaying else { return }
        position = player.currentTime
        updateCursor()
    }

    private func updateCursor() {
        let current = Self.line(at: position, in: lines)
        if cursor.segmentID != current { cursor.segmentID = current }
    }

    /// The last line that has started. A little tolerance lands a jump on the line it targeted.
    static func line(at time: TimeInterval, in lines: [(start: TimeInterval, id: UUID)]) -> UUID? {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time + 0.05 { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? lines[low - 1].id : nil
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
