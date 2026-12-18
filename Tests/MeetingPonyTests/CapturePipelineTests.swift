import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import MeetingPony

/// Audio leaves the real-time callback through a lock-free ring, and a drain turns it into one
/// continuous, timestamped 16 kHz stream per input.
struct CapturePipelineTests {
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var audio: [CapturedAudio] = []
        private(set) var stalls: [Bool] = []

        func add(_ captured: CapturedAudio) { lock.withLock { audio.append(captured) } }
        func stall(_ stalled: Bool) { lock.withLock { stalls.append(stalled) } }
        var buffers: [CapturedAudio] { lock.withLock { audio } }
        var seconds: Double { buffers.reduce(0) { $0 + Double($1.buffer.frameLength) / 16_000 } }
        var silentSeconds: Double {
            buffers.filter { audio in
                audio.level == 0 && UnsafeBufferPointer(start: audio.buffer.floatChannelData![0], count: Int(audio.buffer.frameLength))
                    .allSatisfy { $0 == 0 }
            }.reduce(0) { $0 + Double($1.buffer.frameLength) / 16_000 }
        }
    }

    private func hostTime(_ seconds: TimeInterval) -> UInt64 {
        AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000))
    }

    /// One 10 ms IOProc cycle of a 48 kHz tone.
    private func produce(_ ring: CaptureRing, at seconds: TimeInterval, sampleTime: Double, session: Int = 1) {
        let packet = CaptureRing.Packet(frames: 480, sampleRate: 48_000, cycleHostTime: hostTime(seconds), cycleOffset: 0,
                                        sampleTime: sampleTime, session: session)
        ring.produce(packet) { samples in
            for i in 0..<480 { samples[i] = 0.3 * sinf(Float(i) * 0.13) }
        }
    }

    private func startedDrain(_ received: Received) -> (CaptureRing, CaptureDrain) {
        let ring = CaptureRing()
        let drain = CaptureDrain(ring: ring, label: "test.drain")
        drain.start(onAudio: { received.add($0) }, onStall: { received.stall($0) }, timer: false)
        return (ring, drain)
    }

    @Test func ringHandsOverPacketsInOrderAndDropsWhenFull() {
        let ring = CaptureRing(slotFrames: 4, slotCount: 3)
        for i in 0..<3 {
            #expect(ring.produce(CaptureRing.Packet(frames: 2, session: i)) { $0[0] = Float(i); $0[1] = Float(i) })
        }
        #expect(!ring.produce(CaptureRing.Packet(frames: 2, session: 9)) { _ in })
        #expect(ring.droppedPackets == 1)
        var sessions: [Int] = []
        let count = ring.consume { samples, packet in
            sessions.append(packet.session)
            #expect(samples.count == 2 && samples[0] == Float(packet.session))
        }
        #expect(count == 3 && sessions == [0, 1, 2])
        // Slots are reused once read.
        #expect(ring.produce(CaptureRing.Packet(frames: 1, session: 3)) { $0[0] = 3 })
        var reused: [Float] = []
        #expect(ring.consume { samples, _ in reused = Array(samples) } == 1)
        #expect(reused == [3])
    }

    @Test func continuousAudioIsConvertedAndStampedWithItsCaptureTime() {
        let received = Received()
        let (ring, drain) = startedDrain(received)
        let t0 = ProcessInfo.processInfo.systemUptime
        for i in 0..<100 { produce(ring, at: t0 + Double(i) * 0.01, sampleTime: Double(i) * 480) }
        drain.poll(now: t0 + 1)
        drain.stop()
        // One second in; only the converter's sub-millisecond filter delay is still held back.
        #expect(abs(received.seconds - 1) < 0.002)
        #expect(received.silentSeconds == 0)
        #expect(abs((received.buffers.first?.hostTime ?? 0) - t0) < 1e-6)
        #expect(abs((received.buffers.last?.hostTime ?? 0) - (t0 + 0.99)) < 1e-6)
        #expect(received.stalls.isEmpty)
    }

    @Test func audioTheDeviceLostBecomesSilenceOfTheSameLength() {
        let received = Received()
        let (ring, drain) = startedDrain(received)
        let t0 = ProcessInfo.processInfo.systemUptime
        // Half a second, then sample time skips 0.25 s, then another half second.
        for i in 0..<50 { produce(ring, at: t0 + Double(i) * 0.01, sampleTime: Double(i) * 480) }
        for i in 75..<125 { produce(ring, at: t0 + Double(i) * 0.01, sampleTime: Double(i) * 480) }
        drain.stop()
        #expect(abs(received.seconds - 1.25) < 0.002)
        #expect(abs(received.silentSeconds - 0.25) < 0.001)
    }

    @Test func aDeviceRestartingItsIOKeepsTheTimelineOnTheClock() {
        let received = Received()
        let (ring, drain) = startedDrain(received)
        let t0 = ProcessInfo.processInfo.systemUptime
        // A sample-rate change restarts the device: sample time starts over 0.18 s later.
        for i in 0..<50 { produce(ring, at: t0 + Double(i) * 0.01, sampleTime: 500_000 + Double(i) * 480) }
        for i in 0..<50 { produce(ring, at: t0 + 0.68 + Double(i) * 0.01, sampleTime: Double(i) * 480) }
        drain.stop()
        #expect(abs(received.seconds - 1.18) < 0.002)
        #expect(abs(received.silentSeconds - 0.18) < 0.001)
    }

    @Test func movingToAnotherDeviceKeepsTheTimelineOnTheClock() {
        let received = Received()
        let (ring, drain) = startedDrain(received)
        let t0 = ProcessInfo.processInfo.systemUptime
        // The second device starts 0.3 s after the first stopped, with its own sample time.
        for i in 0..<50 { produce(ring, at: t0 + Double(i) * 0.01, sampleTime: Double(i) * 480, session: 1) }
        for i in 0..<50 { produce(ring, at: t0 + 0.8 + Double(i) * 0.01, sampleTime: 9_000_000 + Double(i) * 480, session: 2) }
        drain.stop()
        #expect(abs(received.seconds - 1.3) < 0.002)
        #expect(abs(received.silentSeconds - 0.3) < 0.001)
    }

    @Test func reportsWhenAudioStopsArrivingAndWhenItReturns() {
        let received = Received()
        let (ring, drain) = startedDrain(received)
        let t0 = ProcessInfo.processInfo.systemUptime
        produce(ring, at: t0, sampleTime: 0)
        drain.poll(now: t0 + 0.1)
        drain.poll(now: t0 + 1.5)
        #expect(received.stalls.isEmpty)
        drain.poll(now: t0 + 2.2)
        drain.poll(now: t0 + 3)
        #expect(received.stalls == [true])
        produce(ring, at: t0 + 3, sampleTime: 3 * 48_000)
        drain.poll(now: t0 + 3.1)
        #expect(received.stalls == [true, false])
        drain.stop()
    }

    @Test func inputChannelsAreAveragedToMono() {
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var stereo: [Float] = [0.2, 0.4, 0.6, 0.8]
        var mono: [Float] = [1.0, 0.0]
        var output = [Float](repeating: 9, count: 2)
        stereo.withUnsafeMutableBytes { first in
            mono.withUnsafeMutableBytes { second in
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(first.count), mData: first.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(second.count), mData: second.baseAddress)
                #expect(HALInputProc.frameCount(list, bytesPerSample: 4) == 2)
                output.withUnsafeMutableBufferPointer {
                    HALInputProc.mixToMono(list, sample: .float32, from: 0, count: 2, into: $0.baseAddress!)
                }
            }
        }
        #expect(abs(output[0] - (0.2 + 0.4 + 1.0) / 3) < 1e-6)
        #expect(abs(output[1] - (0.6 + 0.8 + 0.0) / 3) < 1e-6)
    }

    @Test func integerInputIsScaledToFloat() {
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(list.unsafeMutablePointer) }
        var samples: [Int16] = [16_384, -32_768]
        var output = [Float](repeating: 9, count: 2)
        samples.withUnsafeMutableBytes { bytes in
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            #expect(HALInputProc.frameCount(list, bytesPerSample: 2) == 2)
            output.withUnsafeMutableBufferPointer {
                HALInputProc.mixToMono(list, sample: .int16, from: 0, count: 2, into: $0.baseAddress!)
            }
        }
        #expect(output == [0.5, -1])
    }
}
