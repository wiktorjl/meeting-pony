import Combine
import Foundation
import SwiftUI
import Testing
@testable import MeetingPony

struct UIPerfFixTests {
    // MARK: - LiveSpectrumBars Scaling & Color Calibration (Perf #1)

    @Test func spectrumScalingDoesNotClipNormalSpeechAndFloorsQuietNoise() {
        // StreamingAudioResampler maps -58..-8 dBFS onto 0...1.
        // Normal speech (-26 to -16 dBFS -> ~0.64 to ~0.84) must not clip to 1.0.
        let levelMinus26 = StreamingAudioResampler.perceptualLevel(fromRMS: Float(pow(10.0, -26.0 / 20.0)))
        let levelMinus20 = StreamingAudioResampler.perceptualLevel(fromRMS: Float(pow(10.0, -20.0 / 20.0)))
        let levelMinus16 = StreamingAudioResampler.perceptualLevel(fromRMS: Float(pow(10.0, -16.0 / 20.0)))

        let scaled26 = LiveSpectrumBars.scaledLevel(for: levelMinus26)
        let scaled20 = LiveSpectrumBars.scaledLevel(for: levelMinus20)
        let scaled16 = LiveSpectrumBars.scaledLevel(for: levelMinus16)

        #expect(scaled26 > 0.5 && scaled26 < 0.70)
        #expect(scaled20 > 0.70 && scaled20 < 0.80)
        #expect(scaled16 > 0.80 && scaled16 < 0.86)
        #expect(scaled26 < scaled20 && scaled20 < scaled16)
        #expect(scaled16 < 1.0)

        // Direct mid-range values remain unclipped and monotonic.
        #expect(abs(LiveSpectrumBars.scaledLevel(for: 0.50) - 0.50) < 0.001)
        #expect(abs(LiveSpectrumBars.scaledLevel(for: 0.85) - 0.85) < 0.001)

        // Quiet noise and silence floor cleanly at 0.10.
        #expect(LiveSpectrumBars.scaledLevel(for: 0.0) == 0.10)
        #expect(LiveSpectrumBars.scaledLevel(for: 0.05) == 0.10)
        #expect(LiveSpectrumBars.scaledLevel(for: 0.09) == 0.10)
        #expect(LiveSpectrumBars.scaledLevel(for: -0.25) == 0.10)
        #expect(LiveSpectrumBars.scaledLevel(for: .nan) == 0.10)

        // Loud ceiling clamps at 1.0.
        #expect(LiveSpectrumBars.scaledLevel(for: 1.0) == 1.0)
        #expect(LiveSpectrumBars.scaledLevel(for: 1.4) == 1.0)
    }

    @Test func spectrumColorThresholdsSeparateQuietNormalAndLoudSpeech() {
        #expect(LiveSpectrumBars.barColor(for: 0.30, isActive: true) == AppTheme.ledMint)
        #expect(LiveSpectrumBars.barColor(for: 0.64, isActive: true) == AppTheme.ledAmber)
        #expect(LiveSpectrumBars.barColor(for: 0.84, isActive: true) == AppTheme.ledAmber)
        #expect(LiveSpectrumBars.barColor(for: 0.90, isActive: true) == AppTheme.signalOrange)
    }

    // MARK: - LiveClock 1 Hz Boundary Updates (Perf #7)

    @MainActor @Test func liveClockOnlyPublishesOnWholeSecondBoundaries() {
        let meters = LiveMeters()
        defer { meters.stop() }

        var emissions = 0
        let cancellable = meters.clock.objectWillChange.sink { _ in
            emissions += 1
        }
        defer { cancellable.cancel() }

        #expect(meters.clock.wholeSeconds == 0)

        // Sub-second ticks within 0..<1 must not trigger clock updates.
        for step in 1...19 {
            meters.sampleTick(at: Double(step) * 0.05)
        }
        #expect(meters.clock.wholeSeconds == 0)
        #expect(emissions == 0)

        // Crossing 1.0s publishes exactly once.
        meters.sampleTick(at: 1.0)
        #expect(meters.clock.wholeSeconds == 1)
        #expect(emissions == 1)

        // Subsequent fractional updates within 1..<2 do not publish.
        meters.sampleTick(at: 1.25)
        meters.sampleTick(at: 1.75)
        meters.sampleTick(at: 1.99)
        #expect(meters.clock.wholeSeconds == 1)
        #expect(emissions == 1)

        // Crossing 2.0s publishes once more.
        meters.elapsedSeconds = 2.0
        #expect(meters.clock.wholeSeconds == 2)
        #expect(emissions == 2)

        // Starting a new recording resets wholeSeconds back to 0.
        meters.start(wallClock: false)
        #expect(meters.clock.wholeSeconds == 0)
        #expect(emissions == 3)
    }

    // MARK: - Silent Microphone Detection & Per-Input Waveforms (Capture #8 / Perf #5)

    @MainActor @Test func silentMicrophoneTriggersAtFifteenSecondsAndClearsOnAudio() {
        let meters = LiveMeters()
        defer { meters.stop() }

        var silenceTransitions: [Bool] = []
        let cancellable = meters.$isMicrophoneSilent
            .dropFirst()
            .sink { silenceTransitions.append($0) }
        defer { cancellable.cancel() }

        // With mic tracking disabled, silence never triggers.
        meters.start(wallClock: false, trackRemote: true, trackMicSilence: false)
        meters.sampleTick(at: 0)
        meters.sampleTick(at: 20)
        #expect(meters.isMicrophoneSilent == false)
        #expect(silenceTransitions.isEmpty)

        // Enable mic tracking: continuous zero input triggers at >= 15s and publishes once.
        meters.start(wallClock: false, trackRemote: true, trackMicSilence: true)
        meters.sampleTick(at: 0)
        meters.sampleTick(at: 7.5)
        meters.sampleTick(at: 14.95)
        #expect(meters.isMicrophoneSilent == false)
        #expect(silenceTransitions.isEmpty)

        meters.sampleTick(at: 15.0)
        #expect(meters.isMicrophoneSilent == true)
        #expect(silenceTransitions == [true])

        // Additional zero ticks must not re-publish the same boolean state.
        meters.sampleTick(at: 15.05)
        meters.sampleTick(at: 18.0)
        #expect(meters.isMicrophoneSilent == true)
        #expect(silenceTransitions == [true])

        // Non-zero mic audio clears silence immediately.
        meters.micAccumulator.push(0.35)
        meters.sampleTick(at: 18.05)
        #expect(meters.isMicrophoneSilent == false)
        #expect(silenceTransitions == [true, false])

        // Continuous silence starting again after speech triggers after another 15s.
        meters.sampleTick(at: 18.10)
        meters.sampleTick(at: 33.05)
        #expect(meters.isMicrophoneSilent == false)
        meters.sampleTick(at: 33.10)
        #expect(meters.isMicrophoneSilent == true)
        #expect(silenceTransitions == [true, false, true])

        // Stopping clears silent state.
        meters.stop()
        #expect(meters.isMicrophoneSilent == false)
        #expect(silenceTransitions == [true, false, true, false])
    }

    @MainActor @Test func perInputWaveformsTrackRemoteAndMicIndependently() {
        let meters = LiveMeters()
        defer { meters.stop() }

        meters.start(wallClock: false, trackRemote: true, trackMicSilence: true)
        meters.remoteAccumulator.push(0.72)
        meters.sampleTick(at: 0.05)

        #expect(meters.remoteWaveform.last ?? 0 >= 0.70)
        #expect(meters.micWaveform.last ?? 1 <= 0.06)

        meters.micAccumulator.push(0.60)
        meters.sampleTick(at: 0.10)

        #expect(meters.micWaveform.last ?? 0 >= 0.58)
    }
}
