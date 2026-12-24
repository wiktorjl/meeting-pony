import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import MeetingPony

/// Verifies the audio capture, shared clock, resampler, model-wait, and diarization alignment fixes.
struct AudioArchitectureFixTests {
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var audio: [CapturedAudio] = []
        private var stallEvents: [Bool] = []

        func add(_ captured: CapturedAudio) { lock.withLock { audio.append(captured) } }
        func stall(_ stalled: Bool) { lock.withLock { stallEvents.append(stalled) } }
        var buffers: [CapturedAudio] { lock.withLock { audio } }
        var stalls: [Bool] { lock.withLock { stallEvents } }
        var seconds: Double { buffers.reduce(0) { $0 + Double($1.buffer.frameLength) / 16_000 } }
        var silentSeconds: Double {
            buffers.filter { item in
                guard item.level == 0, let ptr = item.buffer.floatChannelData?[0] else { return false }
                return UnsafeBufferPointer(start: ptr, count: Int(item.buffer.frameLength)).allSatisfy { $0 == 0 }
            }.reduce(0) { $0 + Double($1.buffer.frameLength) / 16_000 }
        }
    }

    private func hostTime(_ seconds: TimeInterval) -> UInt64 {
        AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000))
    }

    private func produce(_ ring: CaptureRing, at seconds: TimeInterval, sampleTime: Double, session: Int = 1) {
        let packet = CaptureRing.Packet(frames: 480, sampleRate: 48_000, cycleHostTime: hostTime(seconds), cycleOffset: 0,
                                        sampleTime: sampleTime, session: session)
        ring.produce(packet) { samples in
            for i in 0..<480 { samples[i] = 0.3 * sinf(Float(i) * 0.13) }
        }
    }

    // MARK: - RecordingClock

    @Test func recordingClockAlignsLateStartAndIgnoresSmallJitter() {
        let clock = RecordingClock()
        clock.open(at: 100.0)

        // Call starts immediately on time.
        #expect(clock.missing(for: .call, hostTime: 100.0, frameCount: 1_600) == 0)
        // Small 5 ms jitter on call does not insert silence (< 20 ms threshold).
        #expect(clock.missing(for: .call, hostTime: 100.105, frameCount: 1_600) == 0)

        // Microphone starts 1.5 s late: must receive 1.5 s (24,000 frames) of silence.
        let micGap = clock.missing(for: .microphone, hostTime: 101.5, frameCount: 1_600)
        #expect(micGap == 24_000)
        #expect(clock.frameCount(for: .microphone) == 25_600)
    }

    @Test func recordingClockExcludesPauseTimeAcrossMultiplePausesAndResumes() {
        let clock = RecordingClock()
        clock.open(at: 1_000.0)

        // Call records 5.0 s, mic records 4.5 s before pause.
        #expect(clock.missing(for: .call, hostTime: 1_000.0, frameCount: 80_000) == 0)
        #expect(clock.missing(for: .microphone, hostTime: 1_000.0, frameCount: 72_000) == 0)
        clock.pause()

        // 120 seconds pass while paused.
        clock.open(at: 1_120.0)

        // Call resumes right at 1_120.0 -> 0 silence (pause time is omitted).
        #expect(clock.missing(for: .call, hostTime: 1_120.0, frameCount: 16_000) == 0)
        #expect(clock.frameCount(for: .call) == 96_000)

        // Mic resumes 0.1 s after reopen -> catches up its 0.5 s pre-pause deficit + 0.1 s = 0.6 s.
        let micResumeGap = clock.missing(for: .microphone, hostTime: 1_120.1, frameCount: 16_000)
        #expect(micResumeGap == 9_600)
        #expect(clock.frameCount(for: .microphone) == 97_600)

        // Second pause for 300 seconds, then resume.
        clock.pause()
        clock.open(at: 1_420.0)
        // Call was at 96,000, mic was at 97,600 (base = 97,600).
        let callSecondResumeGap = clock.missing(for: .call, hostTime: 1_420.0, frameCount: 16_000)
        #expect(callSecondResumeGap == 1_600)
        #expect(clock.frameCount(for: .call) == 113_600)
        #expect(clock.missing(for: .microphone, hostTime: 1_420.0, frameCount: 16_000) == 0)
        #expect(clock.frameCount(for: .microphone) == 113_600)
    }

    @Test func recordingClockDoesNotCapOutagesOver60Seconds() {
        let clock = RecordingClock()
        clock.open(at: 50.0)
        #expect(clock.missing(for: .call, hostTime: 50.0, frameCount: 16_000) == 0)

        // 90-second outage on call: full 90 s (1,440,000 frames) must be returned without 60 s cap.
        let gap = clock.missing(for: .call, hostTime: 141.0, frameCount: 16_000)
        #expect(gap == 90 * 16_000)
        #expect(clock.frameCount(for: .call) == 92 * 16_000)
    }

    // MARK: - CaptureDrain

    @Test func captureDrainFillsOutagesLongerThan60SecondsWithoutTruncation() {
        let received = Received()
        let ring = CaptureRing()
        let drain = CaptureDrain(ring: ring, label: "test.long-outage")
        drain.start(onAudio: { received.add($0) }, onStall: { received.stall($0) }, timer: false)

        let t0 = 1_000.0
        for i in 0..<10 { produce(ring, at: t0 + Double(i) * 0.01, sampleTime: Double(i) * 480, session: 1) }
        // 90-second outage (session switch after long drop)
        for i in 0..<10 { produce(ring, at: t0 + 90.10 + Double(i) * 0.01, sampleTime: Double(i) * 480, session: 2) }
        drain.stop()

        #expect(abs(received.silentSeconds - 90.0) < 0.01)
        #expect(abs(received.seconds - 90.2) < 0.02)
        // Silence is emitted in <= 1-second chunks so buffers stay bounded.
        for buf in received.buffers {
            #expect(buf.buffer.frameLength <= 16_000)
        }
    }

    @Test func captureDrainIgnoresHostTimeJitterOnContiguousSampleStream() {
        let received = Received()
        let ring = CaptureRing()
        let drain = CaptureDrain(ring: ring, label: "test.jitter")
        drain.start(onAudio: { received.add($0) }, onStall: { received.stall($0) }, timer: false)

        let t0 = 500.0
        let jitterPattern: [TimeInterval] = [0.0, 0.003, -0.002, 0.004, -0.003, 0.002, -0.004, 0.003, -0.001, 0.005]
        for i in 0..<100 {
            let jitter = jitterPattern[i % jitterPattern.count]
            produce(ring, at: t0 + Double(i) * 0.01 + jitter, sampleTime: Double(i) * 480, session: 1)
        }
        drain.stop()

        #expect(received.silentSeconds == 0)
        #expect(abs(received.seconds - 1.0) < 0.003)
    }

    @Test func captureDrainResyncsWhenContiguousDriftExceedsThreshold() {
        let received = Received()
        let ring = CaptureRing()
        let drain = CaptureDrain(ring: ring, label: "test.drift")
        drain.start(onAudio: { received.add($0) }, onStall: { received.stall($0) }, timer: false)

        let t0 = 500.0
        for i in 0..<20 {
            produce(ring, at: t0 + Double(i) * 0.01, sampleTime: Double(i) * 480, session: 1)
        }
        // Genuine 80 ms host-time jump even though sampleTime stays contiguous.
        for i in 20..<40 {
            produce(ring, at: t0 + 0.08 + Double(i) * 0.01, sampleTime: Double(i) * 480, session: 1)
        }
        drain.stop()

        #expect(abs(received.silentSeconds - 0.08) < 0.002)
    }

    @Test func captureDrainDiscardsLeftoverRingPacketsAcrossRestart() {
        let received = Received()
        let ring = CaptureRing()
        let drain = CaptureDrain(ring: ring, label: "test.leftover")

        // Stale packet sitting in the ring before a 5-minute pause.
        let tBeforePause = 100.0
        produce(ring, at: tBeforePause, sampleTime: 0, session: 1)

        // Start a fresh session 300 s later: leftover packet must be discarded, not turned into 300 s of silence.
        drain.start(onAudio: { received.add($0) }, onStall: { received.stall($0) }, timer: false)
        let tAfterPause = 400.0
        for i in 0..<10 {
            produce(ring, at: tAfterPause + Double(i) * 0.01, sampleTime: Double(i) * 480, session: 2)
        }
        drain.stop()

        #expect(received.silentSeconds == 0)
        #expect(abs(received.seconds - 0.1) < 0.003)
        #expect(abs((received.buffers.first?.hostTime ?? 0) - tAfterPause) < 0.001)
    }

    @Test func captureDrainDoesNotStallUntilStallTimerIsArmed() {
        let received = Received()
        let ring = CaptureRing()
        let drain = CaptureDrain(ring: ring, label: "test.arm-stall", stallAfter: 2.0)

        drain.start(onAudio: { received.add($0) }, onStall: { received.stall($0) }, timer: false, armStallTimer: false)
        let t0 = 1_000.0
        // Slow device startup taking 5 seconds must not fire a stall before armStallTimer().
        drain.poll(now: t0 + 5.0)
        #expect(received.stalls.isEmpty)

        // Arm stall timer once AudioDeviceStart finishes.
        drain.armStallTimer(now: t0 + 5.0)
        drain.poll(now: t0 + 6.5)
        #expect(received.stalls.isEmpty)
        drain.poll(now: t0 + 7.2)
        #expect(received.stalls == [true])
        drain.stop()
    }

    @Test func recoveryBackoffIsProgressive() {
        #expect(MicrophoneCapture.recoveryBackoffDelays == [5, 10, 20])
        #expect(CoreAudioProcessTap.recoveryBackoffDelays == [5, 10, 20])
    }

    // MARK: - StreamingAudioResampler Opposite-Phase Stereo

    @Test func oppositePhaseStereoFloat32NonInterleavedDoesNotCancelToSilence() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: false))
        let count = 1_600
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let left = try #require(buffer.floatChannelData?[0])
        let right = try #require(buffer.floatChannelData?[1])
        for i in 0..<count {
            let s = 0.5 * sinf(Float(2 * Double.pi * 440 * Double(i) / 16_000))
            left[i] = s
            right[i] = -s // Exact opposite phase: averaging would yield all zeros.
        }

        let converted = try #require(StreamingAudioResampler().convertTo16kMono(buffer))
        let samples = UnsafeBufferPointer(start: converted.buffer.floatChannelData![0], count: Int(converted.buffer.frameLength))
        let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
        #expect(rms > 0.30)
        #expect(converted.level > 0.5)
    }

    @Test func oppositePhaseStereoInt16InterleavedDoesNotCancelToSilence() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 2, interleaved: true))
        let count = 1_600
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let ptr = try #require(buffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self))
        for i in 0..<count {
            let s = Int16(16_000 * sin(2 * Double.pi * 440 * Double(i) / 16_000))
            ptr[i * 2] = s
            ptr[i * 2 + 1] = -s
        }

        let converted = try #require(StreamingAudioResampler().convertTo16kMono(buffer))
        let samples = UnsafeBufferPointer(start: converted.buffer.floatChannelData![0], count: Int(converted.buffer.frameLength))
        let rms = sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
        #expect(rms > 0.30)
        #expect(converted.level > 0.5)
    }

    // MARK: - waitUntilReady Timeout & Cancellation

    @Test func speakerActivityWaitUntilReadyTimesOutAndCancelsPromptly() async {
        let hangingStore = SpeakerActivityModelStore(testLoader: {
            try? await Task.sleep(for: .seconds(60))
            return false
        })

        let t0 = ContinuousClock.now
        let ready = await hangingStore.waitUntilReady(timeout: 0.15)
        let elapsed = t0.duration(to: ContinuousClock.now)
        #expect(!ready)
        #expect(elapsed < .milliseconds(600))

        // Task cancellation must exit promptly even with a 25-second timeout.
        let cancelStart = ContinuousClock.now
        let waiter = Task {
            await hangingStore.waitUntilReady(timeout: 25)
        }
        try? await Task.sleep(for: .milliseconds(80))
        waiter.cancel()
        let cancelledResult = await waiter.value
        let cancelElapsed = cancelStart.duration(to: ContinuousClock.now)
        #expect(!cancelledResult)
        #expect(cancelElapsed < .milliseconds(500))
    }

    @Test func neuralEmbedderWaitUntilReadyTimesOutAndCancelsPromptly() async {
        let hangingEmbedder = NeuralSpeakerEmbedder(testLoader: {
            try? await Task.sleep(for: .seconds(60))
            return false
        })

        let t0 = ContinuousClock.now
        let ready = await hangingEmbedder.waitUntilReady(timeout: 0.15)
        let elapsed = t0.duration(to: ContinuousClock.now)
        #expect(!ready)
        #expect(elapsed < .milliseconds(600))

        let cancelStart = ContinuousClock.now
        let waiter = Task {
            await hangingEmbedder.waitUntilReady(timeout: 25)
        }
        try? await Task.sleep(for: .milliseconds(80))
        waiter.cancel()
        let cancelledResult = await waiter.value
        let cancelElapsed = cancelStart.duration(to: ContinuousClock.now)
        #expect(!cancelledResult)
        #expect(cancelElapsed < .milliseconds(500))
    }

    @Test func waitUntilReadyReturnsImmediatelyWhenLoaderSucceedsOrFails() async {
        let fastSuccess = SpeakerActivityModelStore(testLoader: {
            try? await Task.sleep(for: .milliseconds(40))
            return true
        })
        let t0 = ContinuousClock.now
        let ok = await fastSuccess.waitUntilReady(timeout: 25)
        #expect(ok)
        #expect(t0.duration(to: ContinuousClock.now) < .milliseconds(500))

        let fastFail = NeuralSpeakerEmbedder(testLoader: {
            try? await Task.sleep(for: .milliseconds(40))
            return false
        })
        let t1 = ContinuousClock.now
        let failed = await fastFail.waitUntilReady(timeout: 25)
        #expect(!failed)
        #expect(t1.duration(to: ContinuousClock.now) < .milliseconds(500))
    }

    // MARK: - SpeakerActivityStream Error Alignment & Pause Flush

    private enum MockDiarizerError: Error { case inferenceFailed }

    /// Deterministic mock mirroring Nemotron3StreamingFrontend's 72-frame chunk + 32-frame right context.
    private final class MockActivityEngine: SpeakerActivityEngine {
        let chunkFrames = 72
        let rightContextFrames = 32
        var throwOnChunkIndex: Set<Int> = []
        /// Returns active speaker slot for a given real/engine frame index (or nil for silence).
        var slotForFrame: (Int) -> Int?

        private(set) var streamedFrameCount = 0
        private var totalSamples = 0
        private var nextCoreFrame = 0
        private var chunkCounter = 0

        init(slotForFrame: @escaping (Int) -> Int?) {
            self.slotForFrame = slotForFrame
        }

        func reset() {
            streamedFrameCount = 0
            totalSamples = 0
            nextCoreFrame = 0
            chunkCounter = 0
        }

        func appendAudio(_ samples: [Float]) {
            totalSamples += samples.count
        }

        func processBufferedAudio() throws -> [SpeakerActivityChunk] {
            var out: [SpeakerActivityChunk] = []
            let availableFrames = totalSamples / 160
            while nextCoreFrame + chunkFrames + rightContextFrames <= availableFrames {
                let start = nextCoreFrame
                nextCoreFrame += chunkFrames
                let idx = chunkCounter
                chunkCounter += 1
                if throwOnChunkIndex.contains(idx) {
                    throw MockDiarizerError.inferenceFailed
                }
                var probs = [Float](repeating: 0, count: chunkFrames * SpeakerActivityStream.slotCount)
                for f in 0..<chunkFrames {
                    if let slot = slotForFrame(start + f) {
                        probs[f * SpeakerActivityStream.slotCount + slot] = 1.0
                    }
                }
                streamedFrameCount += chunkFrames
                out.append(SpeakerActivityChunk(probabilities: probs, frameCount: chunkFrames, numSpeakers: SpeakerActivityStream.slotCount))
            }
            return out
        }

        func finishStream() throws -> [SpeakerActivityChunk] {
            var out: [SpeakerActivityChunk] = []
            let availableFrames = totalSamples / 160
            while nextCoreFrame < availableFrames {
                let start = nextCoreFrame
                let count = min(chunkFrames, availableFrames - nextCoreFrame)
                nextCoreFrame += count
                var probs = [Float](repeating: 0, count: count * SpeakerActivityStream.slotCount)
                for f in 0..<count {
                    if let slot = slotForFrame(start + f) {
                        probs[f * SpeakerActivityStream.slotCount + slot] = 1.0
                    }
                }
                streamedFrameCount += count
                out.append(SpeakerActivityChunk(probabilities: probs, frameCount: count, numSpeakers: SpeakerActivityStream.slotCount))
            }
            return out
        }
    }

    @Test func speakerActivityStreamInferenceErrorDoesNotShiftLaterSpeakerLabels() {
        // Chunk 0 (0..72): speaker 1; Chunk 1 (72..144): throws; Chunk 2 (144..216): speaker 2.
        let engine = MockActivityEngine { frame in
            if frame < 72 { return 1 }
            if frame < 144 { return 3 }
            return 2
        }
        engine.throwOnChunkIndex = [1]

        let stream = SpeakerActivityStream(engine: engine, chunkFrames: 72, pausePadFrames: 112)
        // Feed 3.0 seconds of audio in 200 ms batches so chunks run one at a time.
        let batch = [Float](repeating: 0.1, count: 3_200)
        for _ in 0..<15 {
            batch.withUnsafeBufferPointer { stream.append($0) }
        }
        stream.finishInput()
        stream.waitForCoverage(through: 3.0, timeout: 2.0)

        // Chunk 0 [0.0, 0.72) -> speaker 1
        let m0 = stream.slotMass(from: 0.0, to: 0.72)
        #expect(m0[1] > 0.70)
        #expect(m0[2] == 0)

        // Chunk 1 [0.72, 1.44) failed -> zero-activity rows (no shift!)
        let m1 = stream.slotMass(from: 0.72, to: 1.44)
        #expect(m1.allSatisfy { $0 == 0 })

        // Chunk 2 [1.44, 2.16) -> speaker 2 at its exact original timestamp!
        let m2 = stream.slotMass(from: 1.44, to: 2.16)
        #expect(m2[2] > 0.70)
        #expect(m2[1] == 0)
    }

    @Test func speakerActivityStreamFlushForPauseAttributesTailAndPreservesResumeAlignment() {
        // Real audio frames 0..<150 (1.50 s) are speaker 1; after 112 pad frames (150..<262),
        // resumed real audio frames 262..<412 (timeline 1.50 s .. 3.00 s) are speaker 2.
        let engine = MockActivityEngine { engineFrame in
            if engineFrame < 150 { return 1 }
            if engineFrame < 262 { return nil } // synthetic pause silence
            return 2
        }

        let stream = SpeakerActivityStream(engine: engine, chunkFrames: 72, pausePadFrames: 112)
        // Feed 1.50 s (150 frames = 24,000 samples). Without flushForPause, lookahead leaves 0.72..1.50 uncovered.
        let prePause = [Float](repeating: 0.1, count: 24_000)
        prePause.withUnsafeBufferPointer { stream.append($0) }

        // Pause mid-sentence and flush!
        stream.flushForPause()
        stream.waitForCoverage(through: 1.60, timeout: 1.5)

        // Tail words [0.72, 1.50) must now be covered and attributed to speaker 1!
        #expect(abs(stream.coveredSeconds - 1.50) < 0.02)
        let tailMass = stream.slotMass(from: 0.80, to: 1.50)
        #expect(tailMass[1] > 0.65)
        #expect(tailMass[2] == 0)

        // Resume with 1.50 s of speaker 2 -> must land right at [1.50, 3.00) with zero shift!
        let postResume = [Float](repeating: 0.1, count: 24_000)
        postResume.withUnsafeBufferPointer { stream.append($0) }
        stream.finishInput()
        stream.waitForCoverage(through: 3.0, timeout: 2.0)

        #expect(abs(stream.coveredSeconds - 3.0) < 0.02)
        let resumedMass = stream.slotMass(from: 1.50, to: 3.00)
        #expect(resumedMass[2] > 1.45)
        #expect(resumedMass[1] == 0)
    }
}
