import Accelerate
import Foundation

/// Partition the 16 kHz stream at pauses. Never depend on Apple hearing a
/// sentence before sending it to Ultra. Only the final short frame may be
/// smaller than 40 ms. Every sample belongs to exactly one window.
struct SpeechWindows {
    struct Window: Sendable {
        let samples: [Float]
        let firstFrame: Int
        var start: Double { Double(firstFrame) / 16_000 }
        var end: Double { Double(firstFrame + samples.count) / 16_000 }
    }

    private var samples: [Float] = []
    private var offset = 0
    private var quietFrames = 0
    private var peakRMS: Float = 0
    private var lowestPower = Float.infinity
    private var splitAt = 0

    mutating func append(_ frame: [Float]) -> Window? {
        guard !frame.isEmpty else { return nil }
        samples += frame
        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(frame.count))
        // Scale down the pause threshold for a soft input. Treating all
        // low-level speech as silence would cut it into sub-second snippets.
        peakRMS = max(peakRMS, rms)
        let threshold = min(0.0015, max(0.00001, peakRMS * 0.08))
        quietFrames = rms < threshold ? quietFrames + frame.count : 0
        // Give short turns more context. A smaller pause is enough once a
        // speaker has been talking for several seconds.
        let pause = samples.count > 4 * 16_000 ? 3_200 : 4_480
        if quietFrames >= pause { return flush() }

        // Continuous speech or a noisy room must still update notes live.
        // Cut near the quietest point in the last two seconds.
        if samples.count >= 7 * 16_000, rms < lowestPower {
            lowestPower = rms
            splitAt = samples.count - frame.count / 2
        }
        if samples.count >= 9 * 16_000 { return take(splitAt > 0 ? splitAt : samples.count) }
        return nil
    }

    mutating func flush() -> Window? { samples.isEmpty ? nil : take(samples.count) }

    private mutating func take(_ count: Int) -> Window {
        let result = Window(samples: Array(samples.prefix(count)), firstFrame: offset)
        offset += count
        samples.removeFirst(count)
        lowestPower = .infinity
        if samples.isEmpty { peakRMS = 0 }
        splitAt = 0
        quietFrames = min(quietFrames, samples.count)
        return result
    }
}

/// Apple and Parakeet can disagree about sentence boundaries. Keep Apple
/// finals only as a backup. Slice by audio time so a late Apple final cannot
/// repeat a committed line, even if it straddles the switch to fallback.
struct PrimaryTranscript {
    private(set) var through: Double = 0
    private(set) var usingApple = false
    private var utterance = 0
    private var backup: [LiveTranscriptionEvent] = []
    private var partial: LiveTranscriptionEvent?
    private var previewThrough = 0.0
    private var missed: [Range<Double>] = []

    mutating func apple(_ event: LiveTranscriptionEvent) -> [LiveTranscriptionEvent] {
        var output: [LiveTranscriptionEvent] = []
        if event.isFinal {
            // An empty decode can also mean silence. Only fill it with speech
            // that Apple's sentence recognizer actually finalized there.
            for range in missed {
                if let line = clipped(event, to: range, number: max(0, utterance - 1)) { output.append(line) }
            }
            missed.removeAll { $0.upperBound <= event.endTime }
        }
        guard let next = clipped(event, to: through ..< .infinity, number: utterance) else { return output }
        if usingApple {
            output.append(next)
            if event.isFinal { utterance += 1 }
        } else {
            if event.isFinal {
                backup.append(next)
                partial = partial.flatMap { clipped($0, to: event.endTime ..< .infinity, number: utterance) }
            } else {
                partial = next
            }
            if let preview = preview() { output.append(preview) }
        }
        return output
    }

    mutating func commit(_ window: SpeechWindows.Window, words: [TimedWord], silent: Bool) -> [LiveTranscriptionEvent] {
        let range = window.start..<window.end
        var output: [LiveTranscriptionEvent] = []
        if let first = words.first, let last = words.last {
            let timed = words.map { TimedWord(text: $0.text, start: window.start + $0.start,
                                              end: window.start + $0.end, confidence: $0.confidence) }
            let scores = timed.compactMap(\.confidence)
            output.append(LiveTranscriptionEvent(text: timed.map(\.text).joined(), startTime: window.start + first.start,
                                                 endTime: window.start + last.end, isFinal: true,
                                                 confidence: scores.isEmpty ? nil : scores.reduce(0, +) / Double(scores.count),
                                                 words: timed, utterance: utterance, engine: .parakeet))
        } else if !silent {
            output += backup.compactMap { clipped($0, to: range, number: utterance) }
            missed.append(range)
            missed.removeAll { $0.upperBound < window.end - 120 }
        }
        let hadPreview = !backup.isEmpty || partial != nil
        if hadPreview && output.isEmpty {
            output.append(LiveTranscriptionEvent(text: "", startTime: window.start, endTime: window.end,
                                                 isFinal: false, confidence: nil, utterance: utterance))
        }
        through = window.end
        previewThrough = through
        utterance += 1
        backup = backup.compactMap { clipped($0, to: through ..< .infinity, number: utterance) }
        partial = partial.flatMap { clipped($0, to: through ..< .infinity, number: utterance) }
        if let preview = preview() { output.append(preview) }
        return output
    }

    mutating func fallBack() -> [LiveTranscriptionEvent] {
        usingApple = true
        var events = backup
        backup = []
        if let partial { events.append(partial) }
        partial = nil
        return events.map { event in
            var copy = event
            copy.utterance = utterance
            if event.isFinal { utterance += 1 }
            return copy
        }
    }

    private mutating func preview() -> LiveTranscriptionEvent? {
        let events = backup + (partial.map { [$0] } ?? [])
        // Speech can finalize an earlier phrase after fast Dictation has
        // already shown the next few words. Don't rewind the visible caption.
        guard let first = events.first, let last = events.last, last.endTime >= previewThrough else { return nil }
        previewThrough = last.endTime
        return LiveTranscriptionEvent(text: events.map(\.text).joined(separator: " "), startTime: first.startTime,
                                      endTime: last.endTime, isFinal: false, confidence: nil, utterance: utterance)
    }

    private func clipped(_ event: LiveTranscriptionEvent, to range: Range<Double>, number: Int) -> LiveTranscriptionEvent? {
        guard event.endTime > range.lowerBound, event.startTime < range.upperBound else { return nil }
        if event.startTime >= range.lowerBound && event.endTime <= range.upperBound {
            var copy = event
            copy.utterance = number
            return copy
        }
        let words = event.words.filter { range.contains(($0.start + $0.end) / 2) }
        guard let first = words.first, let last = words.last else { return nil }
        let text = words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return LiveTranscriptionEvent(text: text, startTime: max(range.lowerBound, first.start),
                                      endTime: min(range.upperBound, last.end), isFinal: event.isFinal,
                                      confidence: event.confidence, words: words, utterance: number)
    }
}

/// One ordered worker per input. The capture queue never runs inference or
/// waits on an actor. Finishing drains both the last audio and Apple's backup.
final class ParakeetStream: Sendable {
    typealias Decoder = @Sendable ([Float]) async throws -> [TimedWord]
    private enum Input: Sendable {
        case audio([Float])
        case apple(LiveTranscriptionEvent)
        case flush
    }

    private let input: AsyncStream<Input>.Continuation
    private let worker: Task<Void, Never>

    init(decode: @escaping Decoder, onEvent: @escaping @Sendable (LiveTranscriptionEvent) -> Void,
         onProgress: @escaping @Sendable (Double) -> Void, onFailure: @escaping @Sendable () -> Void) {
        let (stream, continuation) = AsyncStream<Input>.makeStream()
        input = continuation
        worker = Task.detached(priority: .userInitiated) {
            var audio = SpeechWindows()
            var transcript = PrimaryTranscript()
            func recognize(_ window: SpeechWindows.Window) async {
                let silent = !window.samples.contains { abs($0) > 0.00001 }
                do {
                    let words = silent ? [] : try await decode(window.samples)
                    for event in transcript.commit(window, words: words, silent: silent) { onEvent(event) }
                    onProgress(window.end)
                } catch {
                    for event in transcript.fallBack() { onEvent(event) }
                    onFailure()
                }
            }
            for await item in stream {
                switch item {
                case .apple(let event):
                    for result in transcript.apple(event) { onEvent(result) }
                case .audio(let frame):
                    if !transcript.usingApple, let window = audio.append(frame) { await recognize(window) }
                case .flush:
                    if !transcript.usingApple, let window = audio.flush() { await recognize(window) }
                }
            }
            if !transcript.usingApple, let window = audio.flush() { await recognize(window) }
        }
    }

    func append(_ frame: [Float]) { input.yield(.audio(frame)) }
    func apple(_ event: LiveTranscriptionEvent) { input.yield(.apple(event)) }
    func flush() { input.yield(.flush) }
    func finish() async {
        input.finish()
        await worker.value
    }
    deinit { input.finish() }
}
