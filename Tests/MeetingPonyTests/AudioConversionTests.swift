import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

/// Capture buffers arrive in 10 ms chunks at the device's rate and must reach speech recognition
/// and the speaker models as clean 16 kHz mono audio.
struct AudioConversionTests {
    private func tone(_ frequency: Double, rate: Double, seconds: Double = 1) -> [Float] {
        (0..<Int(rate * seconds)).map { 0.5 * Float(sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    /// Streams `samples` through one resampler in 10 ms buffers, like a capture callback.
    private func resample(_ samples: [Float], rate: Double) throws -> [Float] {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let resampler = StreamingAudioResampler()
        let chunk = Int(rate / 100)
        var output: [Float] = []
        for start in stride(from: 0, to: samples.count, by: chunk) {
            let count = min(chunk, samples.count - start)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            for i in 0..<count { buffer.floatChannelData![0][i] = samples[start + i] }
            if let converted = resampler.convertTo16kMono(buffer) {
                #expect(converted.buffer.format.sampleRate == 16_000 && converted.buffer.format.channelCount == 1)
                output += UnsafeBufferPointer(start: converted.buffer.floatChannelData![0],
                                              count: Int(converted.buffer.frameLength))
            }
        }
        return output
    }

    /// Output level relative to the 0.5-amplitude input tone, in dB, once the filter has settled.
    private func gain(_ output: [Float]) -> Double {
        let settled = output.dropFirst(1_600)
        let meanSquare = settled.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, settled.count))
        return 10 * log10(max(meanSquare, 1e-20) / 0.125)
    }

    @Test(arguments: [48_000.0, 44_100.0, 24_000.0])
    func speechPassesAndHigherFrequenciesDoNotFoldBack(rate: Double) throws {
        #expect(abs(gain(try resample(tone(1_000, rate: rate), rate: rate))) < 0.5)
        #expect(abs(gain(try resample(tone(4_000, rate: rate), rate: rate))) < 0.5)
        // 16 kHz audio can't hold 10 kHz. Without an anti-aliasing filter it came back
        // as a 6 kHz tone at -3 to -7 dB, inside the band speech recognition listens to.
        #expect(gain(try resample(tone(10_000, rate: rate), rate: rate)) < -60)
    }

    @Test func streamingKeepsEverySample() throws {
        // Ten seconds in 10 ms buffers. Only the filter's sub-millisecond delay is held back.
        let output = try resample(tone(440, rate: 48_000, seconds: 10), rate: 48_000)
        #expect(abs(output.count - 160_000) <= 32)
    }

    @Test func channelsAreAveragedToMono() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 2, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let samples = try #require(buffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self))
        for (i, value) in [Int16(16_384), 0, 8_192, 8_192, -16_384, 0, 0, 0].enumerated() { samples[i] = value }
        let converted = try #require(StreamingAudioResampler().convertTo16kMono(buffer))
        let mono = Array(UnsafeBufferPointer(start: converted.buffer.floatChannelData![0], count: Int(converted.buffer.frameLength)))
        #expect(mono == [0.25, 0.25, -0.25, 0])
        #expect(converted.level > 0)
    }
}
