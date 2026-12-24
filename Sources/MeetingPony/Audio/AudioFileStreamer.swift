@preconcurrency import AVFoundation
import Foundation

enum AudioFileError: LocalizedError, Equatable {
    case unreadable(fileName: String)
    case emptyAudio(fileName: String)

    var errorDescription: String? {
        switch self {
        case let .unreadable(fileName):
            return "Meeting Pony can’t read “\(fileName)”. Make sure it’s a valid audio file (WAV, MP3, M4A, or AIFF)."
        case let .emptyAudio(fileName):
            return "“\(fileName)” contains no audio."
        }
    }
}

struct AudioFileStreamResult: Sendable, Equatable {
    let framesRead: AVAudioFramePosition
    let expectedFrames: AVAudioFramePosition
    let durationRead: TimeInterval
    let expectedDuration: TimeInterval
    let error: String?
    let wasCancelled: Bool

    /// True if streaming ended due to a read error, was cancelled, or stopped noticeably short of the
    /// file's declared length (allowing a small codec priming/padding tolerance).
    var isIncomplete: Bool {
        if error != nil || wasCancelled { return true }
        guard expectedFrames > 0 else { return false }
        if expectedDuration - durationRead > 0.5 { return true }
        let sampleRate = expectedDuration > 0 ? Double(expectedFrames) / expectedDuration : 0
        let toleranceFrames: AVAudioFramePosition = sampleRate > 0
            ? max(1024, AVAudioFramePosition(sampleRate * 0.5))
            : 1024
        return framesRead + toleranceFrames < expectedFrames
    }
}

/// Keeps a file that is read faster than real time close to what its consumers have processed.
///
/// Reading ahead without a limit queues the whole file in memory, and the speaker buffers only keep
/// recent audio (10 minutes of samples, 15 minutes of speaker activity). A long import then reached
/// its early sentences after their audio was gone, and gave them all to one speaker.
struct ReadAheadLimit: Sendable {
    /// Seconds of audio the reader may be ahead of `processedThrough`: a few megabytes, far inside
    /// those buffers, and longer than anyone talks without the recognizer finishing a sentence.
    var maxLead: TimeInterval = 120
    /// A consumer that makes no progress for this long has stopped (for example, a failed
    /// recognizer). The reader then stops waiting instead of holding the file back forever.
    var stallTimeout: TimeInterval = 20
    /// Audio time, in seconds, that every consumer has finished with.
    let processedThrough: @Sendable () -> TimeInterval

    /// Waits until `fed` is within `maxLead` of the consumers. Returns false if they stalled.
    func waitUntilWithinLead(of fed: TimeInterval) async -> Bool {
        var progress = processedThrough()
        var lastAdvance = ProcessInfo.processInfo.systemUptime
        while fed - progress > maxLead, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
            let now = processedThrough()
            if now > progress {
                progress = now
                lastAdvance = ProcessInfo.processInfo.systemUptime
            } else if ProcessInfo.processInfo.systemUptime - lastAdvance > stallTimeout {
                return false
            }
        }
        return true
    }
}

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

        /// Returns true if it waited for a resume.
        func waitIfPaused() async -> Bool {
            guard lock.withLock({ paused }) else { return false }
            await withCheckedContinuation { continuation in
                let waiting = lock.withLock {
                    if paused { waiter = continuation }
                    return paused
                }
                if !waiting { continuation.resume() }
            }
            return true
        }
    }

    /// Validates that `url` is a readable audio file with at least one audio frame and returns its
    /// declared duration in seconds, throwing a user-friendly `AudioFileError` instead of raw CoreAudio codes.
    static func validateReadableFile(at url: URL) throws -> TimeInterval {
        let fileName = url.lastPathComponent
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value == 0 {
            throw AudioFileError.emptyAudio(fileName: fileName)
        }
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            throw AudioFileError.unreadable(fileName: fileName)
        }
        let sampleRate = audioFile.processingFormat.sampleRate
        guard audioFile.length > 0, sampleRate > 0 else {
            throw AudioFileError.emptyAudio(fileName: fileName)
        }
        return Double(audioFile.length) / sampleRate
    }

    private static func friendlyReadError(_ error: Error, fileName: String) -> String {
        let nsError = error as NSError
        if nsError.domain == NSOSStatusErrorDomain {
            return "Stopped reading “\(fileName)” because the audio file is damaged or truncated."
        }
        return "Stopped reading “\(fileName)”: \(error.localizedDescription)"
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

    /// Streams `url` chunk-by-chunk (100ms chunks) at `speedMultiplier` (1.0 = real time, 0 = as fast as
    /// possible). `readAhead` holds a fast read back to what its consumers have processed.
    func start(
        fileURL: URL,
        playAudioOutLoud: Bool,
        speedMultiplier: Double = 1.0,
        readAhead: ReadAheadLimit? = nil,
        onAudio: @escaping @Sendable (CapturedAudio) -> Void,
        onProgress: @escaping @Sendable (TimeInterval, TimeInterval) -> Void,
        onFinished: @escaping @Sendable () -> Void,
        onComplete: (@Sendable (AudioFileStreamResult) -> Void)? = nil
    ) throws {
        stop()

        let fileName = fileURL.lastPathComponent
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value == 0 {
            throw AudioFileError.emptyAudio(fileName: fileName)
        }
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: fileURL)
        } catch {
            throw AudioFileError.unreadable(fileName: fileName)
        }
        let sourceFormat = audioFile.processingFormat
        let expectedFrames = audioFile.length
        guard expectedFrames > 0, sourceFormat.sampleRate > 0 else {
            throw AudioFileError.emptyAudio(fileName: fileName)
        }
        let totalDuration = Double(expectedFrames) / sourceFormat.sampleRate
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
            var framesRead: AVAudioFramePosition = 0
            var readError: String?
            var readAhead = readAhead
            // In real time, each chunk is due at a fixed point on a clock started at the first chunk
            // (and again after each pause), so processing time and sleep overshoot (about 7 ms per
            // sleep) don't pile up and leave the transcript seconds behind the audio playing out loud.
            var clock: (uptime: TimeInterval, audio: TimeInterval)?

            while !Task.isCancelled {
                if let limit = readAhead, !(await limit.waitUntilWithinLead(of: elapsedSeconds)) {
                    readAhead = nil
                }
                if await playback.waitIfPaused() { clock = nil }
                if Task.isCancelled { break }
                if expectedFrames > 0 && audioFile.framePosition >= expectedFrames {
                    break
                }
                guard let readBuf = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames) else {
                    readError = "Couldn’t allocate an audio buffer while reading “\(fileName)”."
                    break
                }
                do {
                    try audioFile.read(into: readBuf, frameCount: chunkFrames)
                } catch {
                    readError = Self.friendlyReadError(error, fileName: fileName)
                    break
                }

                if readBuf.frameLength == 0 {
                    break
                }

                framesRead += AVAudioFramePosition(readBuf.frameLength)
                let chunkDuration = Double(readBuf.frameLength) / sourceFormat.sampleRate
                if let converted = resampler.convertTo16kMono(readBuf) {
                    // A file has no capture time; stamp the chunk as if it had just been heard.
                    onAudio(CapturedAudio(buffer: converted.buffer, level: converted.level,
                                          hostTime: ProcessInfo.processInfo.systemUptime - chunkDuration))
                }

                elapsedSeconds += chunkDuration
                onProgress(min(elapsedSeconds, totalDuration), totalDuration)

                if speedMultiplier > 0 {
                    let now = ProcessInfo.processInfo.systemUptime
                    let start = clock ?? (uptime: now, audio: elapsedSeconds - chunkDuration)
                    clock = start
                    let due = start.uptime + (elapsedSeconds - start.audio) / speedMultiplier
                    if due > now { try? await Task.sleep(for: .seconds(due - now)) }
                }
            }

            let cancelled = Task.isCancelled
            let result = AudioFileStreamResult(
                framesRead: framesRead,
                expectedFrames: expectedFrames,
                durationRead: elapsedSeconds,
                expectedDuration: totalDuration,
                error: readError,
                wasCancelled: cancelled
            )
            onComplete?(result)
            if !cancelled {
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
