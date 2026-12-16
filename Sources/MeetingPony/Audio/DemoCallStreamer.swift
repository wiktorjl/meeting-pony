@preconcurrency import AVFoundation
import Foundation

/// Streams an audio file (such as the bundled multi-speaker demo call or an imported recording)
/// in real-time chunks (or fast-forward) through the exact same transcription & speaker-diarization pipeline
/// as a live conference call, optionally playing the audio out loud through the Mac's speakers.
final class AudioFileStreamer {
    private var streamTask: Task<Void, Never>?
    private var audioPlayer: AVAudioPlayer?
    private var playback: Playback?

    // Each stream owns its own pause state so stopping a paused file wakes only that reader.
    private final class Playback: @unchecked Sendable {
        private let lock = NSLock()
        private var paused = false
        private var waiter: CheckedContinuation<Void, Never>?

        func pause() { lock.withLock { paused = true } }

        func resume() {
            let pending = lock.withLock {
                paused = false
                defer { waiter = nil }
                return waiter
            }
            pending?.resume()
        }

        func waitIfPaused() async {
            guard lock.withLock({ paused }) else { return }
            await withCheckedContinuation { continuation in
                let waiting = lock.withLock {
                    if paused { waiter = continuation }
                    return paused
                }
                if !waiting { continuation.resume() }
            }
        }
    }

    func pause() {
        playback?.pause()
        audioPlayer?.pause()
    }

    func resume() {
        playback?.resume()
        audioPlayer?.play()
    }

    func stop() {
        streamTask?.cancel()
        playback?.resume()
        playback = nil
        streamTask = nil
        audioPlayer?.stop()
        audioPlayer = nil
    }

    /// Streams `url` chunk-by-chunk (100ms chunks) at `speedMultiplier` (1.0 = real time, 0 = as fast as possible).
    func start(
        fileURL: URL,
        playAudioOutLoud: Bool,
        speedMultiplier: Double = 1.0,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void,
        onProgress: @escaping @Sendable (TimeInterval, TimeInterval) -> Void,
        onFinished: @escaping @Sendable () -> Void
    ) throws {
        stop()

        let audioFile = try AVAudioFile(forReading: fileURL)
        let sourceFormat = audioFile.processingFormat
        let totalDuration = Double(audioFile.length) / sourceFormat.sampleRate
        let resampler = StreamingAudioResampler()
        let playback = Playback()
        self.playback = playback

        if playAudioOutLoud && speedMultiplier > 0 {
            let player = try? AVAudioPlayer(contentsOf: fileURL)
            player?.enableRate = true
            player?.rate = Float(speedMultiplier)
            player?.prepareToPlay()
            player?.play()
            self.audioPlayer = player
        }

        streamTask = Task.detached(priority: .userInitiated) {
            let chunkFrames: AVAudioFrameCount = AVAudioFrameCount(max(1600, Int(sourceFormat.sampleRate * 0.1)))
            var elapsedSeconds: TimeInterval = 0

            while !Task.isCancelled {
                await playback.waitIfPaused()
                if Task.isCancelled { return }
                guard let readBuf = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames) else {
                    break
                }
                do {
                    try audioFile.read(into: readBuf, frameCount: chunkFrames)
                } catch {
                    break
                }

                if readBuf.frameLength == 0 {
                    break
                }

                let chunkDuration = Double(readBuf.frameLength) / sourceFormat.sampleRate
                if let converted = resampler.convertTo16kMono(readBuf) {
                    onBuffer(converted.buffer, converted.level)
                }

                elapsedSeconds += chunkDuration
                onProgress(min(elapsedSeconds, totalDuration), totalDuration)

                if speedMultiplier > 0 {
                    let sleepNs = UInt64((chunkDuration / speedMultiplier) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: sleepNs)
                }
            }

            if !Task.isCancelled {
                onFinished()
            }
        }
    }

    static func bundledDemoCallURL() -> URL? {
        // 1. Inside packaged .app bundle Contents/Resources/
        if let url = Bundle.main.url(forResource: "demo_call", withExtension: "wav") {
            return url
        }
        // 2. Inside Contents/Resources/MeetingPony_MeetingPony.bundle
        if let resURL = Bundle.main.resourceURL {
            let nested = resURL
                .appendingPathComponent("MeetingPony_MeetingPony.bundle")
                .appendingPathComponent("Contents/Resources/Resources/demo_call.wav")
            if FileManager.default.fileExists(atPath: nested.path) {
                return nested
            }
        }
        // 3. SwiftPM debug/CLI binary Bundle.module fallback
        if let url = Bundle.module.url(forResource: "demo_call", withExtension: "wav", subdirectory: "Resources") {
            return url
        }
        if let url = Bundle.module.url(forResource: "demo_call", withExtension: "wav") {
            return url
        }
        return nil
    }
}
