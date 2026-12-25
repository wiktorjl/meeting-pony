import AVFoundation
import Foundation
import Synchronization

/// A device can deliver buffers while the other device is still opening.
/// Don't advance either timeline for a failed start or resume.
final class LiveInputGate: Sendable {
    private let open = Atomic(false)
    func activate() { open.store(true, ordering: .releasing) }
    func whenActive(_ sink: @escaping @Sendable (CapturedAudio) -> Void) -> @Sendable (CapturedAudio) -> Void {
        { [self] audio in
            if open.load(ordering: .acquiring) { sink(audio) }
        }
    }
}

/// Aligns live inputs (system audio and microphone) onto one shared recording timeline
/// before buffers fan out to speech recognition and speaker attribution.
///
/// Handles late-starting devices, pauses/resumes (excluding paused time from the recording),
/// and long (>60 s) input outages without truncating silence.
final class RecordingClock: @unchecked Sendable {
    let sampleRate: Double
    /// Minimum shortfall (in frames) before inserting silence, avoiding spurious padding on
    /// minor callback jitter or resampler filter delay (~20 ms at 16 kHz).
    let minGapFrames: Int

    private let lock = NSLock()
    private var baseFrames: Int = 0
    private var epoch: TimeInterval = 0
    private var isOpen = false
    private var frames: [AudioChannel.Kind: Int] = [:]

    init(sampleRate: Double = 16_000, minGapFrames: Int = 320) {
        self.sampleRate = sampleRate
        self.minGapFrames = minGapFrames
    }

    /// Opens (or reopens after a pause) the shared timeline at `uptime`.
    /// Time elapsed while paused is excluded; the timeline resumes from the furthest channel
    /// position emitted so far.
    func open(at uptime: TimeInterval) {
        lock.withLock {
            baseFrames = max(baseFrames, frames.values.max() ?? 0)
            epoch = uptime
            isOpen = true
        }
    }

    /// Marks the clock paused, freezing the timeline base at the furthest channel position so
    /// pause duration is never counted as elapsed audio time.
    func pause() {
        lock.withLock {
            baseFrames = max(baseFrames, frames.values.max() ?? 0)
            isOpen = false
        }
    }

    /// Resets all timeline state for a new recording session.
    func reset() {
        lock.withLock {
            baseFrames = 0
            epoch = 0
            isOpen = false
            frames.removeAll()
        }
    }

    /// Total frames accounted for on `channel` so far.
    func frameCount(for channel: AudioChannel.Kind) -> Int {
        lock.withLock { frames[channel, default: 0] }
    }

    /// Returns the number of silence frames `channel` needs before a buffer of `frameCount`
    /// samples captured at `hostTime`, advancing `channel`'s timeline position by `gap + frameCount`.
    func missing(for channel: AudioChannel.Kind, hostTime: TimeInterval, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        return lock.withLock {
            let have = frames[channel, default: 0]
            guard hostTime.isFinite else {
                frames[channel] = have + frameCount
                return 0
            }
            if !isOpen {
                baseFrames = max(baseFrames, frames.values.max() ?? 0)
                epoch = hostTime
                isOpen = true
            }
            let want = baseFrames + Int(((hostTime - epoch) * sampleRate).rounded())
            let shortfall = want - have
            let gap = shortfall > minGapFrames ? shortfall : 0
            frames[channel] = have + gap + frameCount
            return gap
        }
    }

    /// Convenience overload keyed by `mic: Bool`.
    func missing(mic: Bool, hostTime: TimeInterval, count: Int) -> Int {
        missing(for: mic ? .microphone : .call, hostTime: hostTime, frameCount: count)
    }
}

/// One input of a recording (the call's audio or your microphone) and what processes it:
/// speech recognition, speaker attribution, its level meter and its live caption row.
@MainActor
final class AudioChannel {
    enum Kind: Hashable, Sendable { case call, microphone }

    let kind: Kind
    let diarizer = VoiceDiarizer()
    /// Attribution waits on the speaker model, so each input has its own queue and neither
    /// delays the other.
    let attributionQueue: DispatchQueue
    /// Includes both the callback hop to the UI and its asynchronous speaker work.
    let pendingResults = DispatchGroup()
    let meter: LevelAccumulator
    /// The live caption row for this input.
    let captionID: String
    /// This recording's recognizer for the input, and how its lines are recorded and translated.
    var transcriber: LiveTranscriber?
    var localeIdentifier = "en_US"
    var translatesToEnglish = false
    var segmentSource: AudioChannelSource
    var lastSpeakerPredictAt: TimeInterval = 0
    /// Audio is being captured now (not paused, stopped or still starting).
    var isCapturing = false
    /// The banner shown while this input's audio is interrupted, so its recovery can clear it.
    var interruptionMessage: String?

    init(kind: Kind, meter: LevelAccumulator) {
        self.kind = kind
        self.meter = meter
        switch kind {
        case .call:
            captionID = "remote"
            attributionQueue = DispatchQueue(label: "com.meetingpony.diarization", qos: .userInitiated)
            segmentSource = .remoteCall
        case .microphone:
            captionID = "local"
            attributionQueue = DispatchQueue(label: "com.meetingpony.diarization.mic", qos: .userInitiated)
            segmentSource = .localMicrophone
            // Room and external-speaker acoustics are softer than a digital call feed.
            diarizer.similarityThreshold = 0.855
            diarizer.minVoicedDurationForNewSpeaker = 1.1
        }
    }

    /// Starts a recording's speaker session: new speakers, nothing carried over.
    func beginSession() {
        diarizer.reset()
        lastSpeakerPredictAt = 0
        interruptionMessage = nil
    }

    /// Flushes buffered speaker-activity audio when pausing so tail words of an interrupted
    /// sentence are attributed accurately without advancing the shared recording timeline.
    nonisolated func flushForPause() {
        diarizer.flushForPause()
    }

    /// Hands each captured buffer to the meter, the recognizer and the speaker model. It runs on
    /// the capture's delivery queue, so it only uses objects that are safe to use there.
    /// `recorder` gets exactly what the recognizer gets, so saved audio and transcript times agree.
    nonisolated func sink(for transcriber: LiveTranscriber, echo: AcousticEchoDetector? = nil, clock: RecordingClock? = nil,
                          recorder: SessionAudioRecorder? = nil) -> @Sendable (CapturedAudio) -> Void {
        let meter = meter, diarizer = diarizer, kind = kind, mic = kind == .microphone
        return { audio in
            meter.push(audio.level)
            if let clock {
                let sampleRate = audio.buffer.format.sampleRate > 0 ? audio.buffer.format.sampleRate : clock.sampleRate
                let chunkCapacity = max(1, Int(sampleRate.rounded()))
                var gap = clock.missing(for: kind, hostTime: audio.hostTime, frameCount: Int(audio.buffer.frameLength))
                let from = audio.hostTime - Double(gap) / sampleRate
                var sent = 0
                while gap > 0 {
                    let count = min(gap, chunkCapacity)
                    guard let silence = AVAudioPCMBuffer(pcmFormat: audio.buffer.format, frameCapacity: AVAudioFrameCount(count)),
                          let dst = silence.floatChannelData?[0] else { break }
                    dst.update(repeating: 0, count: count)
                    silence.frameLength = AVAudioFrameCount(count)
                    transcriber.appendBuffer(silence, capturedAt: from + Double(sent) / sampleRate)
                    diarizer.appendAudio(silence)
                    recorder?.append(silence, channel: kind)
                    gap -= count
                    sent += count
                }
            }
            // Only real captured audio goes to the echo detector so synthetic silence never
            // perturbs acoustic delay matching.
            echo?.append(audio, microphone: mic)
            transcriber.appendBuffer(audio.buffer, capturedAt: audio.hostTime)
            diarizer.appendAudio(audio.buffer)
            recorder?.append(audio.buffer, channel: kind)
        }
    }
}
