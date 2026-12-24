import AVFoundation
import Foundation

/// Converts capture buffers to 16 kHz mono Float32, the format every consumer (speech recognition,
/// speaker models, meters) expects, plus a meter level.
///
/// Input may be any common PCM layout (Float32, Int16 or Int32, interleaved or not, any channel
/// count). Channels are averaged to mono, then a streaming `AVAudioConverter` resamples with an
/// anti-aliasing filter whose state carries across buffers. Without that filter, speech energy
/// above 8 kHz (sibilants, clicks) folds back into the band the recognizer listens to.
final class StreamingAudioResampler: @unchecked Sendable {
    let targetSampleRate: Double = 16_000
    let targetFormat: AVAudioFormat

    private let lock = NSLock()
    private var converter: AVAudioConverter?

    init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
    }

    /// Starts a new stream: the next buffer is not filtered together with earlier audio.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        converter = nil
    }

    /// Converts `input` to 16 kHz mono Float32 plus a perceptually scaled level in `0.0...1.0`
    /// (-58 dB to -8 dB). Returns nil for an empty or unsupported buffer. The converter holds back
    /// a few samples (under 1 ms) of filter delay, so output timing trails input by that much.
    func convertTo16kMono(_ input: AVAudioPCMBuffer) -> (buffer: AVAudioPCMBuffer, level: Float)? {
        guard let mono = Self.mixToMono(input) else { return nil }
        let output: AVAudioPCMBuffer
        if abs(mono.format.sampleRate - targetSampleRate) < 1 {
            guard let copy = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: mono.frameLength),
                  let src = mono.floatChannelData?[0], let dst = copy.floatChannelData?[0] else { return nil }
            dst.update(from: src, count: Int(mono.frameLength))
            copy.frameLength = mono.frameLength
            output = copy
        } else {
            guard let resampled = resample(mono) else { return nil }
            output = resampled
        }
        let count = Int(output.frameLength)
        guard count > 0, let samples = output.floatChannelData?[0] else { return nil }

        var sumSq: Float = 0
        for i in 0..<count { sumSq += samples[i] * samples[i] }
        return (output, Self.perceptualLevel(fromRMS: sqrt(sumSq / Float(count))))
    }

    private func resample(_ mono: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if converter?.inputFormat.sampleRate != mono.format.sampleRate {
            converter = AVAudioConverter(from: mono.format, to: targetFormat)
            converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        }
        guard let converter else { return nil }
        // Room for this buffer's share plus the samples the filter held back last time.
        let expected = Double(mono.frameLength) * targetSampleRate / mono.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(expected.rounded(.up)) + 64) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            // One buffer per call. `.noDataNow` keeps the stream open for the next buffer.
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return mono
        }
        return status == .error ? nil : out
    }

    /// Averages every channel into one non-interleaved Float32 buffer at the input's sample rate.
    /// If multi-channel averaging cancels out (e.g. opposite-phase stereo where averaged RMS is
    /// much lower than the loudest individual channel), falls back to the loudest channel.
    private static func mixToMono(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameCount = Int(input.frameLength)
        let srcFormat = input.format
        let channels = max(1, Int(srcFormat.channelCount))
        guard frameCount > 0, srcFormat.sampleRate > 0,
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: srcFormat.sampleRate,
                                             channels: 1, interleaved: false),
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let mono = monoBuffer.floatChannelData?[0] else { return nil }
        monoBuffer.frameLength = AVAudioFrameCount(frameCount)
        let invCh = 1.0 / Float(channels)
        var channelSumSq = channels > 1 ? [Double](repeating: 0, count: channels) : []
        var avgSumSq: Double = 0

        switch srcFormat.commonFormat {
        case .pcmFormatFloat32:
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                    return nil
                }
                if channels == 1 {
                    mono.update(from: ptr, count: frameCount)
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        let base = i * channels
                        for c in 0..<channels {
                            let sample = ptr[base + c]
                            sum += sample
                            channelSumSq[c] += Double(sample) * Double(sample)
                        }
                        let avg = sum * invCh
                        mono[i] = avg
                        avgSumSq += Double(avg) * Double(avg)
                    }
                }
            } else {
                guard let chData = input.floatChannelData else { return nil }
                if channels == 1 {
                    mono.update(from: chData[0], count: frameCount)
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for c in 0..<channels {
                            let sample = chData[c][i]
                            sum += sample
                            channelSumSq[c] += Double(sample) * Double(sample)
                        }
                        let avg = sum * invCh
                        mono[i] = avg
                        avgSumSq += Double(avg) * Double(avg)
                    }
                }
            }

        case .pcmFormatInt16:
            let scale: Float = 1.0 / 32768.0
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) else {
                    return nil
                }
                if channels == 1 {
                    for i in 0..<frameCount { mono[i] = Float(ptr[i]) * scale }
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        let base = i * channels
                        for c in 0..<channels {
                            let sample = Float(ptr[base + c]) * scale
                            sum += sample
                            channelSumSq[c] += Double(sample) * Double(sample)
                        }
                        let avg = sum * invCh
                        mono[i] = avg
                        avgSumSq += Double(avg) * Double(avg)
                    }
                }
            } else {
                guard let chData = input.int16ChannelData else { return nil }
                if channels == 1 {
                    for i in 0..<frameCount { mono[i] = Float(chData[0][i]) * scale }
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for c in 0..<channels {
                            let sample = Float(chData[c][i]) * scale
                            sum += sample
                            channelSumSq[c] += Double(sample) * Double(sample)
                        }
                        let avg = sum * invCh
                        mono[i] = avg
                        avgSumSq += Double(avg) * Double(avg)
                    }
                }
            }

        case .pcmFormatInt32:
            let scale: Float = 1.0 / 2147483648.0
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int32.self) else {
                    return nil
                }
                if channels == 1 {
                    for i in 0..<frameCount { mono[i] = Float(ptr[i]) * scale }
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        let base = i * channels
                        for c in 0..<channels {
                            let sample = Float(ptr[base + c]) * scale
                            sum += sample
                            channelSumSq[c] += Double(sample) * Double(sample)
                        }
                        let avg = sum * invCh
                        mono[i] = avg
                        avgSumSq += Double(avg) * Double(avg)
                    }
                }
            } else {
                guard let chData = input.int32ChannelData else { return nil }
                if channels == 1 {
                    for i in 0..<frameCount { mono[i] = Float(chData[0][i]) * scale }
                } else {
                    for i in 0..<frameCount {
                        var sum: Float = 0
                        for c in 0..<channels {
                            let sample = Float(chData[c][i]) * scale
                            sum += sample
                            channelSumSq[c] += Double(sample) * Double(sample)
                        }
                        let avg = sum * invCh
                        mono[i] = avg
                        avgSumSq += Double(avg) * Double(avg)
                    }
                }
            }

        default:
            return nil
        }

        if channels > 1, let bestChannel = channelSumSq.indices.max(by: { channelSumSq[$0] < channelSumSq[$1] }) {
            let maxChannelRMS = sqrt(channelSumSq[bestChannel] / Double(frameCount))
            let avgRMS = sqrt(avgSumSq / Double(frameCount))
            if maxChannelRMS > 1e-4 && avgRMS < 0.2 * maxChannelRMS {
                copyChannel(bestChannel, from: input, into: mono, frameCount: frameCount, channels: channels)
            }
        }
        return monoBuffer
    }

    private static func copyChannel(_ channel: Int, from input: AVAudioPCMBuffer, into mono: UnsafeMutablePointer<Float>,
                                    frameCount: Int, channels: Int) {
        let srcFormat = input.format
        switch srcFormat.commonFormat {
        case .pcmFormatFloat32:
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return }
                for i in 0..<frameCount { mono[i] = ptr[i * channels + channel] }
            } else if let chData = input.floatChannelData {
                mono.update(from: chData[channel], count: frameCount)
            }
        case .pcmFormatInt16:
            let scale: Float = 1.0 / 32768.0
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) else { return }
                for i in 0..<frameCount { mono[i] = Float(ptr[i * channels + channel]) * scale }
            } else if let chData = input.int16ChannelData {
                for i in 0..<frameCount { mono[i] = Float(chData[channel][i]) * scale }
            }
        case .pcmFormatInt32:
            let scale: Float = 1.0 / 2147483648.0
            if srcFormat.isInterleaved {
                guard let ptr = input.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int32.self) else { return }
                for i in 0..<frameCount { mono[i] = Float(ptr[i * channels + channel]) * scale }
            } else if let chData = input.int32ChannelData {
                for i in 0..<frameCount { mono[i] = Float(chData[channel][i]) * scale }
            }
        default:
            break
        }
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
}
