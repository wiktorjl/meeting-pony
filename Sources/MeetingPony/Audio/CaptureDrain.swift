import AVFoundation
import CoreAudio
import Foundation

/// 16 kHz mono audio from one input, stamped with when its first sample was captured.
struct CapturedAudio: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    /// Meter level, 0...1.
    let level: Float
    /// Capture time of the first sample, on the `ProcessInfo.systemUptime` clock.
    let hostTime: TimeInterval
}

/// Changes in whether an input is delivering audio, reported next to the audio itself.
enum CaptureEvent: Sendable, Equatable {
    /// No audio has arrived for a couple of seconds. The capture keeps trying to recover.
    case interrupted
    /// Audio is arriving again after an interruption.
    case resumed
    /// The microphone moved to another input device (named), because the system default changed.
    case switchedDevice(String)
}

/// Takes captured audio off the real-time thread.
///
/// On its own queue it drains a `CaptureRing`, converts each packet to 16 kHz mono and stamps it
/// with its capture time. It keeps the stream continuous: audio the device lost, or the moment
/// while the microphone moves to another device, becomes silence of the same length, so each
/// input's timeline stays on the recording's clock. It also reports when packets stop arriving.
final class CaptureDrain: @unchecked Sendable {
    let ring: CaptureRing
    /// No packets for this long counts as an interruption.
    let stallAfter: TimeInterval
    /// The longest gap filled with silence.
    let maxGap: TimeInterval = 60

    private let queue: DispatchQueue
    private let resampler = StreamingAudioResampler()
    // Confined to `queue`:
    private var timer: DispatchSourceTimer?
    private var onAudio: (@Sendable (CapturedAudio) -> Void)?
    private var onStall: (@Sendable (Bool) -> Void)?
    private var previous: (session: Int, nextSampleTime: Double, endTime: TimeInterval)?
    private var lastPacketAt: TimeInterval = 0
    private var stalled = false

    init(ring: CaptureRing, label: String, stallAfter: TimeInterval = 2) {
        self.ring = ring
        self.stallAfter = stallAfter
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// Starts delivering on the drain's queue every 10 ms. A new start begins a new timeline:
    /// nothing is inserted for the time before it (a pause is left out of the recording).
    /// `onStall` gets true when audio stops arriving and false when it comes back.
    func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onStall: @escaping @Sendable (Bool) -> Void,
               timer runsTimer: Bool = true) {
        queue.sync {
            self.timer?.cancel()
            self.onAudio = onAudio
            self.onStall = onStall
            previous = nil
            stalled = false
            lastPacketAt = ProcessInfo.processInfo.systemUptime
            resampler.reset()
            guard runsTimer else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.tick(now: ProcessInfo.processInfo.systemUptime) }
            timer.resume()
            self.timer = timer
        }
    }

    /// Delivers what is left in the ring, then stops. Call once the producer has stopped, so the
    /// last few milliseconds of a recording still arrive.
    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            deliverPending()
            onAudio = nil
            onStall = nil
        }
    }

    /// Delivers waiting packets and checks for a stall, as the timer does. For tests.
    func poll(now: TimeInterval) {
        queue.sync { tick(now: now) }
    }

    private func tick(now: TimeInterval) {
        if deliverPending() > 0 {
            lastPacketAt = now
            if stalled {
                stalled = false
                onStall?(false)
            }
        } else if !stalled, onAudio != nil, now - lastPacketAt > stallAfter {
            stalled = true
            onStall?(true)
        }
    }

    @discardableResult
    private func deliverPending() -> Int {
        ring.consume { samples, packet in deliver(samples, packet) }
    }

    private func deliver(_ samples: UnsafeBufferPointer<Float>, _ packet: CaptureRing.Packet) {
        guard let onAudio, let source = samples.baseAddress, !samples.isEmpty, packet.sampleRate > 0 else { return }
        let start = Self.seconds(hostTime: packet.cycleHostTime) + Double(packet.cycleOffset) / packet.sampleRate
        if let previous {
            // The clock shows every gap: lost cycles, a device restarting its IO (a rate change
            // restarts sample time), or the move to another device or a recreated tap. Within one
            // device, sample time also shows lost audio exactly.
            var gap = start - previous.endTime
            if packet.session == previous.session {
                let missing = packet.sampleTime - previous.nextSampleTime
                if missing.isFinite, missing >= 1 { gap = max(gap, missing / packet.sampleRate) }
            } else {
                resampler.reset()
            }
            if gap > 0.003 {
                let filled = min(gap, maxGap)
                deliverSilence(seconds: filled, from: start - filled, to: onAudio)
            }
        }
        previous = (packet.session, packet.sampleTime + Double(samples.count), start + Double(samples.count) / packet.sampleRate)

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: packet.sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.floatChannelData?[0] else { return }
        destination.update(from: source, count: samples.count)
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let converted = resampler.convertTo16kMono(buffer) {
            onAudio(CapturedAudio(buffer: converted.buffer, level: converted.level, hostTime: start))
        }
    }

    private func deliverSilence(seconds: TimeInterval, from time: TimeInterval, to onAudio: @Sendable (CapturedAudio) -> Void) {
        var remaining = Int((seconds * resampler.targetSampleRate).rounded())
        var start = time
        while remaining > 0 {
            let count = min(remaining, Int(resampler.targetSampleRate))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: resampler.targetFormat, frameCapacity: AVAudioFrameCount(count)),
                  let destination = buffer.floatChannelData?[0] else { return }
            destination.update(repeating: 0, count: count)
            buffer.frameLength = AVAudioFrameCount(count)
            onAudio(CapturedAudio(buffer: buffer, level: 0, hostTime: start))
            remaining -= count
            start += Double(count) / resampler.targetSampleRate
        }
    }

    /// Host time (mach ticks) on the `ProcessInfo.systemUptime` clock.
    static func seconds(hostTime: UInt64) -> TimeInterval {
        Double(AudioConvertHostTimeToNanos(hostTime)) / 1_000_000_000
    }
}
