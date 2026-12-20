import FluidAudio
import Foundation
import Testing
@testable import MeetingPony

struct ParakeetStreamTests {
    @Test func routingUsesTheLanguageOfEachInput() {
        #expect(ParakeetModel.language(for: "en_GB") == .english)
        #expect(ParakeetModel.language(for: "pl-PL") == .polish)
        #expect(ParakeetModel.language(for: "ko_KR") == nil)
        #expect(ParakeetModel.language(for: "ja_JP") == nil)
        #expect(ParakeetModel.language(for: "bad") == nil)
    }

    @Test func fragmentsStayTogetherAndKeepUncertainDigits() throws {
        func token(_ piece: String, _ time: Double, _ confidence: Float) -> TokenTiming {
            TokenTiming(token: piece, tokenId: 0, startTime: time, endTime: time + 0.1, confidence: confidence)
        }
        let words = ParakeetModel.words(from: [
            token("▁Meet", 0, 1), token("ing", 0.1, 1), token(" at", 0.3, 1), token(" 2", 0.4, 0.3),
            token("pm", 0.5, 1), token(".", 0.6, 0.1), token(" Next", 0.7, 1), token("!", 0.8, 0.01)
        ], duration: 0.85)
        #expect(words.map(\.text) == ["Meeting", " at", " 2pm.", " Next!"])
        #expect(words.last?.end == 0.85)
        #expect(words.last?.confidence == 1)
        #expect((words[2].confidence ?? 1) < 0.55)
        var transcript = PrimaryTranscript()
        let window = SpeechWindows.Window(samples: Array(repeating: 0.2, count: 16_000), firstFrame: 32_000)
        let final = try #require(transcript.commit(window, words: words, silent: false).first)
        #expect(final.engine == .parakeet && final.startTime == 2 && final.endTime == 2.85)
        let speaker = SpeakerProfile(label: "Sam", colorHex: "#000000")
        let lines = final.sentences(in: AttributedSpeech(speaker: speaker, text: final.text, startTime: 2, endTime: 2.85))
        #expect(lines.map(\.text) == ["Meeting at 2pm.", "Next!"])
        #expect(lines.first?.uncertainWords == ["2pm."])
        #expect(lines.last?.needsReview == false)
    }

    @Test func continuousAndSoftSpeechKeepEverySample() throws {
        var audio = SpeechWindows()
        var supplied: [Float] = []
        var clips: [SpeechWindows.Window] = []
        for i in 0..<500 {
            let frame = [Float](repeating: (i % 2 == 0 ? 0.0004 : 0.0006), count: 640)
            supplied.append(contentsOf: frame)
            if let window = audio.append(frame) { clips.append(window) }
        }
        let tail = audio.flush()
        clips.append(try #require(tail))
        #expect(clips.count == 3)
        #expect(clips.allSatisfy { $0.end - $0.start <= 9.01 })
        #expect(clips.flatMap(\.samples) == supplied)
        #expect(clips.first?.start == 0 && clips.last?.end == 20)
        let extra = audio.flush()
        #expect(extra == nil)
    }

    private var apple: LiveTranscriptionEvent {
        LiveTranscriptionEvent(text: "We own NATO.", startTime: 0, endTime: 1.8, isFinal: true, confidence: 0.999,
                               words: [.init(text: "We", start: 0, end: 0.25),
                                       .init(text: " own", start: 0.3, end: 0.8),
                                       .init(text: " NATO.", start: 1.2, end: 1.8)])
    }
    private var window: SpeechWindows.Window {
        SpeechWindows.Window(samples: Array(repeating: 0.1, count: 16_000), firstFrame: 0)
    }
    private var corrected: [TimedWord] {
        [.init(text: "We", start: 0, end: 0.25), .init(text: " joined", start: 0.3, end: 0.8)]
    }

    @Test func confidentAppleFinalIsOnlyAPreviewAndTheNextWordsSurvive() throws {
        var transcript = PrimaryTranscript()
        let preview = try #require(transcript.apple(apple).first)
        #expect(!preview.isFinal)
        let events = transcript.commit(window, words: corrected, silent: false)
        #expect(events.filter(\.isFinal).map(\.text) == ["We joined"])
        #expect(events.last?.isFinal == false && events.last?.text == "NATO.")
        #expect(events.last?.utterance == preview.utterance + 1)
        let fallback = transcript.fallBack()
        #expect(fallback.map(\.text) == ["NATO."])
        #expect(fallback.first?.startTime == 1.2)
    }

    @Test func aSlowAppleFinalCannotRewindTheFasterPreview() throws {
        var transcript = PrimaryTranscript()
        let live = LiveTranscriptionEvent(text: "We joined the meeting", startTime: 0, endTime: 2.8,
                                          isFinal: false, confidence: nil)
        let displayed = try #require(transcript.apple(live).first)
        #expect(displayed.text == live.text)
        let late = transcript.apple(apple)
        #expect(late.isEmpty)
        let fallback = transcript.fallBack()
        #expect(fallback.filter(\.isFinal).map(\.text) == [apple.text])
    }

    @Test func aLateAppleFinalOnlyRescuesTheUnrecognizedInterval() {
        var transcript = PrimaryTranscript()
        _ = transcript.commit(window, words: corrected, silent: false)
        let next = SpeechWindows.Window(samples: window.samples, firstFrame: 16_000)
        _ = transcript.commit(next, words: [], silent: false)
        let events = transcript.apple(apple)
        #expect(events.map(\.text) == ["NATO."])
        #expect(events.first?.isFinal == true && events.first?.engine == .apple)
    }

    @Test func aLateAppleSentenceCrossingAnEngineFailureIsTrimmed() {
        var transcript = PrimaryTranscript()
        _ = transcript.commit(window, words: corrected, silent: false)
        #expect(transcript.fallBack().isEmpty)
        let fallback = transcript.apple(apple)
        #expect(fallback.map(\.text) == ["NATO."])
        #expect(fallback.first?.isFinal == true)
    }

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [LiveTranscriptionEvent] = []
        func add(_ event: LiveTranscriptionEvent) { lock.withLock { events.append(event) } }
        var finals: [LiveTranscriptionEvent] { lock.withLock { events.filter(\.isFinal) } }
    }

    @Test func pauseAndStopDrainShortUtterancesWithoutApple() async {
        let output = Output()
        let stream = ParakeetStream(decode: { samples in
            [TimedWord(text: "Yes.", start: 0, end: Double(samples.count) / 16_000)]
        }, onEvent: { output.add($0) }, onProgress: { _ in }, onFailure: { Issue.record("Unexpected failure") })
        stream.append([Float](repeating: 0.25, count: 640))
        stream.flush()
        stream.append([Float](repeating: 0, count: 640))
        stream.flush()
        stream.append([Float](repeating: 0.1, count: 320))
        await stream.finish()
        #expect(output.finals.map(\.text) == ["Yes.", "Yes."])
        #expect(output.finals.map(\.startTime) == [0, 0.08])
        #expect(output.finals.allSatisfy { $0.engine == .parakeet })
    }

    @Test func failedInferenceKeepsPendingAndSubsequentAppleSpeech() async {
        struct Failure: Error {}
        let output = Output()
        let stream = ParakeetStream(decode: { _ in throw Failure() },
                                    onEvent: { output.add($0) }, onProgress: { _ in }, onFailure: {})
        stream.apple(apple)
        stream.append(Array(repeating: 0.15, count: 640))
        stream.flush()
        stream.apple(.init(text: "Next.", startTime: 2, endTime: 3, isFinal: true, confidence: 1))
        await stream.finish()
        #expect(output.finals.map(\.text) == ["We own NATO.", "Next."])
        #expect(output.finals.map(\.utterance) == [0, 1])
    }
}
