import AVFoundation
import Foundation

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
    let meter: LevelAccumulator
    /// The live caption row for this input.
    let captionID: String
    /// When the call carried voice, to tell the microphone hearing it from someone speaking.
    /// Call channel only.
    let voiceActivity: VoiceActivityTimeline?

    /// This recording's recognizer for the input, and how its lines are recorded and translated.
    var transcriber: LiveTranscriber?
    var localeIdentifier = "en_US"
    var translatesToEnglish = false
    var segmentSource: AudioChannelSource
    /// The speaker of every line in "Mic = Only You" mode.
    var fixedSpeaker: SpeakerProfile?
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
            voiceActivity = VoiceActivityTimeline()
            segmentSource = .remoteCall
        case .microphone:
            captionID = "local"
            attributionQueue = DispatchQueue(label: "com.meetingpony.diarization.mic", qos: .userInitiated)
            voiceActivity = nil
            segmentSource = .localMicrophone
            // Room and external-speaker acoustics are softer than a digital call feed.
            diarizer.similarityThreshold = 0.855
            diarizer.minVoicedDurationForNewSpeaker = 1.1
        }
    }

    /// Starts a recording's speaker session: new speakers, nothing carried over.
    func beginSession() {
        diarizer.reset()
        voiceActivity?.reset()
        fixedSpeaker = nil
        lastSpeakerPredictAt = 0
        interruptionMessage = nil
    }

    /// Hands each captured buffer to the meter, the recognizer and the speaker model. It runs on
    /// the capture's delivery queue, so it only uses objects that are safe to use there.
    nonisolated func sink(for transcriber: LiveTranscriber) -> @Sendable (CapturedAudio) -> Void {
        let meter = meter, diarizer = diarizer, voiceActivity = voiceActivity
        return { audio in
            meter.push(audio.level)
            if audio.level > 0.28 {
                voiceActivity?.markActive(from: audio.hostTime, duration: Double(audio.buffer.frameLength) / audio.buffer.format.sampleRate)
            }
            transcriber.appendBuffer(audio.buffer, capturedAt: audio.hostTime)
            diarizer.appendAudio(audio.buffer)
        }
    }
}
