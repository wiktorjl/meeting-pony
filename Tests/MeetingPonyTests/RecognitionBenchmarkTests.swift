import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

/// Opt in to compare the shipped, multi-voice demo on this Mac. Installing the
/// primary engine fetches its weights only. Audio never leaves the device.
struct RecognitionBenchmarkTests {
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var finals: [LiveTranscriptionEvent] = []
        func add(_ event: LiveTranscriptionEvent) {
            if event.isFinal { lock.withLock { finals.append(event) } }
        }
        var events: [LiveTranscriptionEvent] { lock.withLock { finals } }
    }

    // Verbatim reference from scripts/generate_demo_audio.py for the bundled WAV.
    private static let reference = """
        Good morning everyone, thanks for joining the Q4 mobile launch sync. Let us quickly review our rollout readiness and lock in our final action items before Friday.
        Morning! On the backend side, the new billing webhook pipeline passed load testing yesterday. I will finish the database migration script and deploy it to staging by Wednesday afternoon.
        That is great news. From design and QA, we found one layout bug on the iPad checkout screen. I am going to send the updated Figma specs to Alex today, and then run a full regression sweep on Thursday.
        Awesome. We also decided to postpone the dark mode analytics chart until version two point one so we do not risk the Monday launch date. Can someone update the release notes?
        I can take that. I will draft the customer release notes and share them in Slack by Thursday morning for everyone to review.
        And I will schedule the go-no-go check-in with marketing for Friday at two PM. Once staging is green, we are ready to ship.
        Perfect, thanks team! I will send out the launch calendar invite right after this call. Talk soon.
        """

    private func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "2.1", with: "two point one")
            .replacingOccurrences(of: "2 pm", with: "two pm")
            .replacingOccurrences(of: "2:00 pm", with: "two pm")
            .replacingOccurrences(of: "2:00 p.m.", with: "two pm")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func distance(_ reference: [String], _ hypothesis: [String]) -> Int {
        var costs = Array(0...hypothesis.count)
        for (i, expected) in reference.enumerated() {
            var row = [i + 1]
            for (j, actual) in hypothesis.enumerated() {
                row.append(min(costs[j] + (expected == actual ? 0 : 1), costs[j + 1] + 1, row[j] + 1))
            }
            costs = row
        }
        return costs[hypothesis.count]
    }

    @Test func wordErrorMetricCountsOmissionsInsertionsAndSubstitutions() {
        #expect(distance(words("One two three four"), words("One three five six")) == 3)
        #expect(distance(words("Two point one."), words("2.1")) == 0)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_BENCHMARK"] == "1"))
    func compareRecognizers() async throws {
        let file = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        let results = Results()
        let apple = LiveTranscriber()
        let primary = LiveTranscriber()
        let appleResults = Results()
        try await ParakeetModel.shared.prepare(download: true)
        try await apple.start(liveDictation: false, preferParakeet: false, onEvent: { appleResults.add($0) }, onError: { Issue.record($0) })
        try await primary.start(liveDictation: false, onEvent: { results.add($0) }, onError: { Issue.record($0) })
        #expect(primary.usesParakeet)
        var pcm: [Float] = []
        let resampler = StreamingAudioResampler()
        while file.framePosition < file.length {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800))
            try file.read(into: buffer)
            let mono = try #require(resampler.convertTo16kMono(buffer)?.buffer)
            let samples = try #require(mono.floatChannelData?[0])
            pcm.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(mono.frameLength)))
            apple.appendBuffer(mono)
            primary.appendBuffer(mono)
        }
        await apple.stopAndFinalize()
        await primary.stopAndFinalize()
        let output = results.events.map(\.text).joined(separator: " ")
        let reference = words(Self.reference)
        func measure(_ engine: String, _ text: String) {
            let hypothesis = words(text)
            let errors = distance(reference, hypothesis)
            let rate = Double(errors) / Double(reference.count)
            let terms = ["Figma", "Slack", "regression sweep", "layout bug", "migration script", "release notes", "dark mode"]
            let recovered = terms.filter { hypothesis.joined(separator: " ").contains($0.lowercased()) }
            print(String(format: "%@ WER %.1f%% (%d edits / %d words), terms %d/%d", engine, rate * 100,
                         errors, reference.count, recovered.count, terms.count))
            print(engine, text)
            #expect(rate < 0.30)
        }
        measure("Speech", appleResults.events.map(\.text).joined(separator: " "))
        if let dictation = try await RecognitionReview.dictation(pcm, localeID: "en_US", hints: []) {
            measure("Dictation", dictation)
        }
        #expect(results.events.allSatisfy { $0.engine == .parakeet && !$0.words.isEmpty })
        measure("Parakeet Ultra · live pipeline", output)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_BENCHMARK"] == "1"))
    func continuousSpeechWithBackgroundNoiseMaintainsAccuracy() async throws {
        let file = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        try await ParakeetModel.shared.prepare(download: true)
        let resampler = StreamingAudioResampler()
        var pcm: [Float] = []
        while file.framePosition < file.length {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800))
            try file.read(into: buffer)
            let mono = try #require(resampler.convertTo16kMono(buffer)?.buffer)
            let samples = try #require(mono.floatChannelData?[0])
            pcm.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(mono.frameLength)))
        }
        // Strip silences > 80 ms and add a -40 dBFS (0.01 RMS) background bed to force
        // continuous overlapping Parakeet windows (the exact regime that broke on YouTube videos).
        var continuous: [Float] = []
        let frame = 640
        var silentRun = 0
        var seed: UInt64 = 42
        for offset in stride(from: 0, to: pcm.count - frame, by: frame) {
            let slice = pcm[offset..<(offset + frame)]
            let rms = sqrt(slice.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame))
            if rms < 0.002 {
                silentRun += 1
                if silentRun > 2 { continue }
            } else {
                silentRun = 0
            }
            for s in slice {
                seed = seed &* 6364136223846793005 &+ 1
                let noise = (Float(seed >> 40) / 16_777_216 - 0.5) * 0.025
                continuous.append(max(-1, min(1, s + noise)))
            }
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let results = Results()
        let transcriber = LiveTranscriber()
        try await transcriber.start(liveDictation: false, onEvent: { results.add($0) }, onError: { Issue.record($0) })
        #expect(transcriber.usesParakeet)
        for offset in stride(from: 0, to: continuous.count, by: 1_600) {
            let count = min(1_600, continuous.count - offset)
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buf.frameLength = AVAudioFrameCount(count)
            continuous.withUnsafeBufferPointer { src in
                buf.floatChannelData![0].update(from: src.baseAddress! + offset, count: count)
            }
            transcriber.appendBuffer(buf)
        }
        await transcriber.stopAndFinalize()
        let output = results.events.map(\.text).joined(separator: " ")
        let reference = words(Self.reference)
        let hypothesis = words(output)
        let errors = distance(reference, hypothesis)
        let rate = Double(errors) / Double(reference.count)
        print(String(format: "Parakeet Ultra · continuous+noise WER %.1f%% (%d edits / %d words), windows=%d",
                     rate * 100, errors, reference.count, results.events.count))
        print("Parakeet Ultra · continuous+noise", output)
        #expect(results.events.count >= 3)
        #expect(rate < 0.12)
    }
}
