import AVFoundation
import Foundation

/// Rock-solid, stateful streaming audio resampler that converts any PCM format
/// (48kHz/44.1kHz/96kHz/16kHz, mono or multi-channel, Float32 or Int16, interleaved or non-interleaved)
/// to 16kHz mono Float32 without using AVAudioConverter's stateful `.noDataNow` path (which can stall).
final class StreamingAudioResampler: @unchecked Sendable {
    let targetSampleRate: Double = 16_000
    let targetFormat: AVAudioFormat

    private let lock = NSLock()
    private var phase: Double = 0
    private var prevSample: Float = 0
    private var hasPrevSample = false

    init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        phase = 0
        prevSample = 0
        hasPrevSample = false
    }

    /// Converts an arbitrary input `AVAudioPCMBuffer` into 16kHz mono Float32 `AVAudioPCMBuffer`
    /// plus a perceptually scaled audio level in `0.0...1.0` (dB scale from -58 dB to -8 dB).
    func convertTo16kMono(_ input: AVAudioPCMBuffer) -> (buffer: AVAudioPCMBuffer, level: Float)? {
        let frameCount = Int(input.frameLength)
        guard frameCount > 0 else { return nil }

        let srcFormat = input.format
        let srcRate = srcFormat.sampleRate
        let channels = max(1, Int(srcFormat.channelCount))
        guard srcRate > 0 else { return nil }

        // 1. Extract mono Float32 samples from any common PCM layout
        var mono = [Float](repeating: 0, count: frameCount)
        let invCh = 1.0 / Float(channels)

        switch srcFormat.commonFormat {
        case .pcmFormatFloat32:
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                    return nil
                }
                for i in 0..<frameCount {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += ptr[base + c] }
                    mono[i] = sum * invCh
                }
            } else {
                guard let chData = input.floatChannelData else { return nil }
                if channels == 1 {
                    let src = chData[0]
                    mono.withUnsafeMutableBufferPointer { dst in
                        dst.baseAddress?.update(from: src, count: frameCount)
                    }
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for c in 0..<channels { sum += chData[c][i] }
                        mono[i] = sum * invCh
                    }
                }
            }

        case .pcmFormatInt16:
            let scale: Float = 1.0 / 32768.0
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) else {
                    return nil
                }
                for i in 0..<frameCount {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += Float(ptr[base + c]) * scale }
                    mono[i] = sum * invCh
                }
            } else {
                guard let chData = input.int16ChannelData else { return nil }
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<channels { sum += Float(chData[c][i]) * scale }
                    mono[i] = sum * invCh
                }
            }

        case .pcmFormatInt32:
            let scale: Float = 1.0 / 2147483648.0
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int32.self) else {
                    return nil
                }
                for i in 0..<frameCount {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += Float(ptr[base + c]) * scale }
                    mono[i] = sum * invCh
                }
            } else {
                guard let chData = input.int32ChannelData else { return nil }
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<channels { sum += Float(chData[c][i]) * scale }
                    mono[i] = sum * invCh
                }
            }

        default:
            return nil
        }

        // 2. Resample to 16,000 Hz using stateful fractional phase accumulator + light anti-aliasing box filter
        let outputSamples: [Float]
        if abs(srcRate - targetSampleRate) < 1.0 {
            outputSamples = mono
        } else {
            lock.lock()
            let step = srcRate / targetSampleRate
            let estimatedOut = Int(Double(frameCount) / step) + 4
            var out: [Float] = []
            out.reserveCapacity(max(1, estimatedOut))

            var pos = phase
            let filterRadius = max(1, Int(floor(step * 0.5)))

            while pos < Double(frameCount) {
                let idx = Int(floor(pos))
                let frac = Float(pos - Double(idx))

                if step >= 2.0 {
                    // Box anti-aliasing average across the decimation window around `idx`
                    let lo = max(0, idx - filterRadius)
                    let hi = min(frameCount - 1, idx + filterRadius)
                    var acc: Float = 0
                    for k in lo...hi { acc += mono[k] }
                    out.append(acc / Float(hi - lo + 1))
                } else {
                    let s0: Float
                    if idx < 0 {
                        s0 = hasPrevSample ? prevSample : mono[0]
                    } else {
                        s0 = mono[min(idx, frameCount - 1)]
                    }
                    let s1 = mono[min(idx + 1, frameCount - 1)]
                    out.append(s0 + (s1 - s0) * frac)
                }
                pos += step
            }

            phase = pos - Double(frameCount)
            prevSample = mono[frameCount - 1]
            hasPrevSample = true
            lock.unlock()
            outputSamples = out
        }

        guard !outputSamples.isEmpty,
              let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(outputSamples.count)),
              let dst = outBuf.floatChannelData?[0] else {
            return nil
        }
        outBuf.frameLength = AVAudioFrameCount(outputSamples.count)

        var sumSq: Float = 0
        for i in 0..<outputSamples.count {
            let v = outputSamples[i]
            dst[i] = v
            sumSq += v * v
        }

        let rms = sqrt(sumSq / Float(outputSamples.count))
        let level = Self.perceptualLevel(fromRMS: rms)
        return (outBuf, level)
    }

    /// Maps RMS amplitude to a natural perceptual 0.0...1.0 meter scale (-58 dB floor to -8 dB ceiling).
    static func perceptualLevel(fromRMS rms: Float) -> Float {
        guard rms > 1e-6 else { return 0 }
        let db = 20.0 * log10(rms)
        let minDB: Float = -58.0
        let maxDB: Float = -8.0
        let normalized = (db - minDB) / (maxDB - minDB)
        return max(0, min(1, normalized))
    }

    /// Direct, zero-state conversion from 16kHz mono Float32 -> 16kHz mono Int16 (SpeechAnalyzer's native format).
    static func convert16kFloatToInt16(_ input: AVAudioPCMBuffer, targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        let count = Int(input.frameLength)
        guard count > 0,
              let src = input.floatChannelData?[0],
              let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        outBuf.frameLength = AVAudioFrameCount(count)

        if targetFormat.isInterleaved {
            guard let dst = outBuf.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) else {
                return nil
            }
            for i in 0..<count {
                let clamped = max(-1.0, min(1.0, src[i]))
                dst[i] = Int16(clamped * 32767.0)
            }
        } else if let dst = outBuf.int16ChannelData?[0] {
            for i in 0..<count {
                let clamped = max(-1.0, min(1.0, src[i]))
                dst[i] = Int16(clamped * 32767.0)
            }
        } else {
            return nil
        }
        return outBuf
    }
}
