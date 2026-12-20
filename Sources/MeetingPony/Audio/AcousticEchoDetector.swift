import Accelerate
import AVFoundation
import Foundation

/// A recording-local reference for the two inputs. Capture queues only copy samples.
/// Recognition compares waveforms on its own queue, before a result reaches the UI.
final class AcousticEchoDetector: @unchecked Sendable {
    private final class History {
        private let lock = NSLock()
        private var samples = [Float](repeating: 0, count: 16_000 * 60)
        private var through: Int?

        func append(_ audio: CapturedAudio) {
            guard let input = audio.buffer.floatChannelData?[0] else { return }
            let count = Int(audio.buffer.frameLength)
            let start = Int((audio.hostTime * 16_000).rounded())
            guard start >= 0, count > 0, count <= samples.count else { return }
            lock.withLock {
                let capacity = samples.count
                if let end = through, start > end {
                    let gap = min(start - end, capacity)
                    let offset = (start - gap) % capacity
                    samples.withUnsafeMutableBufferPointer { p in
                        p.baseAddress!.advanced(by: offset).update(repeating: 0, count: min(gap, capacity - offset))
                        if gap > capacity - offset {
                            p.baseAddress!.update(repeating: 0, count: gap - (capacity - offset))
                        }
                    }
                }
                let offset = start % capacity
                let first = min(count, capacity - offset)
                samples.withUnsafeMutableBufferPointer { p in
                    (p.baseAddress! + offset).update(from: input, count: first)
                    if count > first { p.baseAddress!.update(from: input + first, count: count - first) }
                }
                through = start + count
            }
        }

        func window(start: Int, end: Int) -> [Float]? {
            lock.withLock {
                guard let through, end > start, start >= through - samples.count, start < through else { return nil }
                let count = min(end, through) - start
                let offset = (start + samples.count) % samples.count
                let first = min(count, samples.count - offset)
                var out = Array(samples[offset..<(offset + first)])
                if first < count { out += samples.prefix(count - first) }
                out += repeatElement(0, count: end - start - count)
                return out
            }
        }
    }

    private let call = History()
    private let mic = History()

    func append(_ audio: CapturedAudio, microphone: Bool) {
        (microphone ? mic : call).append(audio)
    }

    enum Evidence: Sendable { case independent, possible, echo }

    func evidence(from start: Double, to end: Double) -> Evidence {
        guard start.isFinite, end.isFinite, end > start, end - start <= 55 else { return .independent }
        let lo = Int((start * 16_000).rounded()), hi = Int((end * 16_000).rounded())
        guard let local = mic.window(start: lo, end: hi),
              let reference = call.window(start: lo - 4_800, end: hi + 320) else { return .independent }
        return Self.compare(mic: local, reference: reference)
    }

    /// Search for the acoustic delay (−20…300 ms) independently in 100 ms frames.
    /// A mixture, an unrelated interjection, or missing reference audio must survive.
    static func matches(mic: [Float], reference: [Float]) -> Bool {
        compare(mic: mic, reference: reference) == .echo
    }

    static func compare(mic: [Float], reference: [Float]) -> Evidence {
        guard mic.count >= 1_600, reference.count >= mic.count else { return .independent }
        // Box-filter to 4 kHz. Both inputs use the same capture clock and sample rate.
        func reduce(_ input: [Float]) -> [Float] {
            var output = [Float](repeating: 0, count: input.count / 4)
            input.withUnsafeBufferPointer { p in
                var coefficients = [Float](repeating: 0.25, count: 4)
                vDSP_desamp(p.baseAddress!, 4, &coefficients, &output, vDSP_Length(input.count / 4), 4)
            }
            return output
        }
        let x = reduce(mic), y = reduce(reference)
        let lags = y.count - x.count + 1
        var dots = [Float](repeating: 0, count: lags)
        var energy = [Double](repeating: 0, count: y.count + 1)
        for i in y.indices { energy[i+1] = energy[i] + Double(y[i] * y[i]) }
        var active = 0, matched = 0
        var delays: [Int] = []
        var reflectedDelays: [Int] = []
        var scores: [Double] = []
        return x.withUnsafeBufferPointer { mic in
            y.withUnsafeBufferPointer { ref in
                for i in stride(from: 0, to: x.count, by: 400) {
                    let n = min(400, x.count - i)
                    guard n >= 160 else { break }
                    var power: Float = 0
                    vDSP_svesq(mic.baseAddress! + i, 1, &power, vDSP_Length(n))
                    guard power > Float(n) * 0.000004 else { continue }
                    active += 1
                    vDSP_conv(ref.baseAddress! + i, 1, mic.baseAddress! + i, 1, &dots, 1, vDSP_Length(lags), vDSP_Length(n))
                    var best = 0.0, delay = 0
                    for j in 0..<lags {
                        let e = energy[i+j+n] - energy[i+j]
                        guard e > 1e-6 else { continue }
                        let score = Double(dots[j] * dots[j]) / (e * Double(power))
                        if score > best { best = score; delay = j }
                    }
                    scores.append(best)
                    if best >= 0.60 { matched += 1; delays.append(delay) }
                    if best >= 0.16 { reflectedDelays.append(delay) }
                }
                func stable(_ offsets: [Int], fraction: Double) -> Bool {
                    guard !offsets.isEmpty else { return false }
                    let median = offsets.sorted()[offsets.count / 2]
                    return Double(offsets.filter { abs($0 - median) <= 32 }.count) >= Double(offsets.count) * fraction
                }
                // Only a clean, consistent copy can be discarded on audio alone.
                if matched >= 1, active - matched < 2, matched * 10 >= active * 9, stable(delays, fraction: 0.9) {
                    let typical = scores.sorted()[active * 3 / 4]
                    if scores.filter({ $0 < typical - 0.15 }).count < 2 { return .echo }
                }
                // Reflections and speaker EQ reduce correlation while retaining a
                // common delay. This can hold a preview for the digital input, but
                // must never remove a final or a quiet interruption by itself.
                if active >= 2, reflectedDelays.count * 3 >= active * 2, stable(reflectedDelays, fraction: 0.7) {
                    return .possible
                }
                return .independent
            }
        }
    }
}
