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

/// One input of a recording (the call's audio or your microphone) and what processes it:
/// speech recognition, speaker attribution, its level meter and its live caption row.
@MainActor
final class AudioChannel {
    enum Kind { case call, microphone }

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

    /// Hands each captured buffer to the meter, the recognizer and the speaker model. It runs on
    /// the capture's delivery queue, so it only uses objects that are safe to use there.
    nonisolated func sink(for transcriber: LiveTranscriber, echo: AcousticEchoDetector? = nil) -> @Sendable (CapturedAudio) -> Void {
        let meter = meter, diarizer = diarizer, mic = kind == .microphone
        return { audio in
            meter.push(audio.level)
            echo?.append(audio, microphone: mic)
            transcriber.appendBuffer(audio.buffer, capturedAt: audio.hostTime)
            diarizer.appendAudio(audio.buffer)
        }
    }
}
