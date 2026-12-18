import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

/// The demo streams in real time next to its audio playing out loud. An import reads at full speed,
/// but only as far ahead as transcription and the speaker model have got.
struct FileStreamingTests {
    private final class Measure: @unchecked Sendable {
        private let lock = NSLock()
        private var fed: TimeInterval = 0
        private(set) var largestLead: TimeInterval = 0

        func add(_ seconds: TimeInterval) -> TimeInterval { lock.withLock { fed += seconds; return fed } }
        func noteLead(_ lead: TimeInterval) { lock.withLock { largestLead = max(largestLead, lead) } }
    }

    /// A 16 kHz file of `seconds`, removed by the caller.
    private func makeFile(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = 0.1 * Float(sin(Double(i) * 0.2)) }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000.0,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
        return url
    }

    /// Streams `url` and returns the wall-clock seconds until it finished. `onFed` gets the audio
    /// delivered so far after each buffer.
    private func stream(_ url: URL, speed: Double, readAhead: ReadAheadLimit? = nil,
                        onFed: @escaping @Sendable (TimeInterval) -> Void = { _ in }) async throws -> TimeInterval {
        let streamer = AudioFileStreamer()
        let measure = Measure()
        let start = ProcessInfo.processInfo.systemUptime
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            do {
                try streamer.start(fileURL: url, playAudioOutLoud: false, speedMultiplier: speed, readAhead: readAhead,
                                   onAudio: { audio in onFed(measure.add(Double(audio.buffer.frameLength) / 16_000)) },
                                   onProgress: { _, _ in }, onFinished: { continuation.resume() })
            } catch {
                continuation.resume(throwing: error)
            }
        }
        return withExtendedLifetime(streamer) { ProcessInfo.processInfo.systemUptime - start }
    }

    @Test func realTimeStreamingKeepsToTheAudioClock() async throws {
        // 3 s of audio at 3x is due in 1 s. Sleeping a fixed time per chunk added each sleep's
        // overshoot (about 7 ms per 100 ms chunk) and fell 5 s behind over the 71 s demo.
        let url = try makeFile(seconds: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let wall = try await stream(url, speed: 3)
        #expect(wall > 0.95 && wall < 1.1, "took \(wall) s")
    }

    @Test func fullSpeedReadStaysWithinTheConsumersLead() async throws {
        let url = try makeFile(seconds: 20)
        defer { try? FileManager.default.removeItem(at: url) }
        let measure = Measure()
        let start = ProcessInfo.processInfo.systemUptime
        // Consumers that process 40 seconds of audio per second.
        let processed: @Sendable () -> TimeInterval = { 40 * (ProcessInfo.processInfo.systemUptime - start) }
        let wall = try await stream(url, speed: 0, readAhead: ReadAheadLimit(maxLead: 2, processedThrough: processed)) { fed in
            measure.noteLead(fed - processed())
        }
        // At most one 100 ms chunk past the limit, and the read waited for the consumers.
        #expect(measure.largestLead <= 2.1 + 1e-9, "read \(measure.largestLead) s ahead")
        #expect(wall > 0.35, "took \(wall) s")
    }

    @Test func stalledConsumerDoesNotHoldTheFileBack() async throws {
        let url = try makeFile(seconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        let wall = try await stream(url, speed: 0, readAhead: ReadAheadLimit(maxLead: 1, stallTimeout: 0.3) { 0 })
        #expect(wall > 0.25 && wall < 3, "took \(wall) s")
    }
}
