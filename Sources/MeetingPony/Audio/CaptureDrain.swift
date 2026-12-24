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
    /// Minimum genuine gap (discontinuity or session change) filled with silence.
    private let discontinuityGapThreshold: TimeInterval = 0.003
    /// Cumulative host-time drift tolerated within a contiguous sample stream before resyncing.
    private let contiguousDriftThreshold: TimeInterval = 0.05

    private let queue: DispatchQueue
    private let resampler = StreamingAudioResampler()
    // Confined to `queue`:
    private var timer: DispatchSourceTimer?
    private var onAudio: (@Sendable (CapturedAudio) -> Void)?
    private var onStall: (@Sendable (Bool) -> Void)?
    private var previous: (session: Int, sampleRate: Double, nextSampleTime: Double, endTime: TimeInterval)?
    private var lastPacketAt: TimeInterval = 0
    private var stallArmed = true
    private var stalled = false

    init(ring: CaptureRing, label: String, stallAfter: TimeInterval = 2) {
        self.ring = ring
        self.stallAfter = stallAfter
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// Starts delivering on the drain's queue every 10 ms. A new start discards any leftover packets
    /// from a previous session and begins a fresh timeline: nothing is inserted for the time before it
    /// (a pause is left out of the recording). `onStall` gets true when audio stops arriving and false
    /// when it comes back. Pass `armStallTimer: false` when starting before `AudioDeviceStart` and
    /// call `armStallTimer()` once device startup completes.
    func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onStall: @escaping @Sendable (Bool) -> Void,
               timer runsTimer: Bool = true,
               armStallTimer: Bool = true) {
        queue.sync {
            startOnQueue(onAudio: onAudio, onStall: onStall, runsTimer: runsTimer, armStallTimer: armStallTimer)
        }
    }

    /// Async version of `start(...)` that does not block the caller thread.
    func startAsync(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                    onStall: @escaping @Sendable (Bool) -> Void,
                    timer runsTimer: Bool = true,
                    armStallTimer: Bool = true) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.startOnQueue(onAudio: onAudio, onStall: onStall, runsTimer: runsTimer, armStallTimer: armStallTimer)
                continuation.resume()
            }
        }
    }

    /// Arms stall detection after `AudioDeviceStart` completes, resetting the stall clock to `now`.
    func armStallTimer(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        queue.async { [weak self] in
            guard let self, self.onAudio != nil else { return }
            self.stallArmed = true
            if !self.stalled {
                self.lastPacketAt = now
            }
        }
    }

    /// Temporarily disarms stall detection while a device is being torn down and restarted.
    func disarmStallTimer() {
        queue.async { [weak self] in
            self?.stallArmed = false
        }
    }

    /// Delivers what is left in the ring, then stops. Call once the producer has stopped, so the
    /// last few milliseconds of a recording still arrive.
    func stop() {
        queue.sync {
            stopOnQueue()
        }
    }

    /// Async version of `stop()` that does not block the caller thread.
    func stopAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.stopOnQueue()
                continuation.resume()
            }
        }
    }

    /// Delivers waiting packets and checks for a stall, as the timer does. For tests.
    func poll(now: TimeInterval) {
        queue.sync { tick(now: now) }
    }

    private func startOnQueue(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                              onStall: @escaping @Sendable (Bool) -> Void,
                              runsTimer: Bool,
                              armStallTimer: Bool) {
        self.timer?.cancel()
        self.timer = nil
        ring.discardPending()
        self.onAudio = onAudio
        self.onStall = onStall
        previous = nil
        stalled = false
        stallArmed = armStallTimer
        lastPacketAt = ProcessInfo.processInfo.systemUptime
        resampler.reset()
        guard runsTimer else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick(now: ProcessInfo.processInfo.systemUptime) }
        timer.resume()
        self.timer = timer
    }

    private func stopOnQueue() {
        timer?.cancel()
        timer = nil
        deliverPending()
        onAudio = nil
        onStall = nil
        previous = nil
        stalled = false
        stallArmed = false
    }

    private func tick(now: TimeInterval) {
        if deliverPending() > 0 {
            lastPacketAt = now
            if stalled {
                stalled = false
                onStall?(false)
            }
        } else if stallArmed, !stalled, onAudio != nil, now - lastPacketAt > stallAfter {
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
        let duration = Double(samples.count) / packet.sampleRate
        let nextEndTime: TimeInterval

        if let previous {
            if packet.session == previous.session && packet.sampleRate == previous.sampleRate {
                let sampleDelta = packet.sampleTime - previous.nextSampleTime
                if sampleDelta.isFinite {
                    if abs(sampleDelta) < 1 {
                        // Contiguous sample stream: trust sample time and ignore small host-time
                        // jitter so 1–3 ms callback jitter never ratchets false silence. Only
                        // resync if cumulative drift exceeds the drift threshold.
                        let drift = start - previous.endTime
                        if drift > contiguousDriftThreshold {
                            deliverSilence(seconds: drift, from: previous.endTime, to: onAudio)
                            nextEndTime = start + duration
                        } else if drift < -contiguousDriftThreshold {
                            nextEndTime = start + duration
                        } else {
                            nextEndTime = previous.endTime + duration
                        }
                    } else if sampleDelta >= 1 {
                        // Genuine dropped frames within the same session.
                        let gap = max(start - previous.endTime, sampleDelta / packet.sampleRate)
                        if gap > discontinuityGapThreshold {
                            deliverSilence(seconds: gap, from: start - gap, to: onAudio)
                            nextEndTime = start + duration
                        } else {
                            nextEndTime = previous.endTime + duration
                        }
                    } else {
                        // Sample time jumped backwards (device restarted IO on the same session).
                        let gap = start - previous.endTime
                        if gap > discontinuityGapThreshold {
                            deliverSilence(seconds: gap, from: start - gap, to: onAudio)
                        }
                        nextEndTime = start + duration
                    }
                } else {
                    // No valid sample time from the device: tolerate small host-time jitter.
                    let drift = start - previous.endTime
                    if drift > contiguousDriftThreshold {
                        deliverSilence(seconds: drift, from: previous.endTime, to: onAudio)
                        nextEndTime = start + duration
                    } else if drift < -contiguousDriftThreshold {
                        nextEndTime = start + duration
                    } else {
                        nextEndTime = previous.endTime + duration
                    }
                }
            } else {
                // Moved to another device, recreated tap, or stream sample rate changed.
                resampler.reset()
                let gap = start - previous.endTime
                if gap > discontinuityGapThreshold {
                    deliverSilence(seconds: gap, from: start - gap, to: onAudio)
                }
                nextEndTime = start + duration
            }
        } else {
            nextEndTime = start + duration
        }
        previous = (packet.session, packet.sampleRate, packet.sampleTime + Double(samples.count), nextEndTime)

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
        guard seconds.isFinite, seconds > 0 else { return }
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
