import Accelerate
import Foundation

/// Partition the 16 kHz stream at genuine pauses when available, or into
/// overlapping context windows during continuous speech. Never cut mid-word
/// without keeping right acoustic context for the next window to re-decode.
struct SpeechWindows {
    struct Window: Sendable {
        let samples: [Float]
        let firstFrame: Int
        /// Global sample index where uncommitted audio begins inside `samples`.
        /// Samples before `commitStartFrame` provide left acoustic context.
        let commitStartFrame: Int
        /// True on a genuine pause or explicit flush (safe to commit through `end`).
        /// False during continuous speech (keep trailing right context uncommitted).
        let isFinalBoundary: Bool

        var start: Double { Double(firstFrame) / 16_000 }
        var end: Double { Double(firstFrame + samples.count) / 16_000 }
        var commitStart: Double { Double(commitStartFrame) / 16_000 }

        init(samples: [Float], firstFrame: Int, commitStartFrame: Int? = nil, isFinalBoundary: Bool = true) {
            self.samples = samples
            self.firstFrame = firstFrame
            self.commitStartFrame = commitStartFrame ?? firstFrame
            self.isFinalBoundary = isFinalBoundary
        }
    }

    static let sampleRate = 16_000
    /// 1.6 s of left acoustic context carried across continuous-speech seams.
    static let leftContextSamples = 25_600
    /// Minimum right context retained uncommitted during continuous speech (~1.8 s).
    static let rightContextSamples = 28_800
    /// Uncommitted audio needed before emitting a continuous-speech window (10 s).
    static let continuousTriggerSamples = 10 * sampleRate
    /// Hard upper bound safely inside Parakeet Ultra's 15 s (240,000-sample) encoder window.
    static let maxWindowSamples = 14 * sampleRate

    private var samples: [Float] = []
    private var bufferStartFrame = 0
    private var committedFrame = 0
    private var quietFrames = 0
    private var speechPeak: Float = 0
    private var noiseFloor: Float = 0
    private var hasNoiseFloor = false
    /// Tracks whether an overlapping window was emitted and not yet explicitly advanced.
    private var pendingAutoAdvanceFrame: Int?

    private var endFrame: Int { bufferStartFrame + samples.count }
    private var uncommittedCount: Int { max(0, endFrame - committedFrame) }

    mutating func append(_ frame: [Float]) -> Window? {
        guard !frame.isEmpty else { return nil }
        if let autoAdvance = pendingAutoAdvanceFrame {
            advance(to: autoAdvance, keepLeftContext: true)
        }
        samples += frame
        var rms: Float = 0
        vDSP_rmsqv(frame, 1, &rms, vDSP_Length(frame.count))

        // Slowly decay peak speech level so a single loud transient does not pin
        // the pause threshold for the rest of a long continuous turn.
        speechPeak = max(rms, speechPeak * 0.992)
        if rms > 0.00001 {
            if !hasNoiseFloor {
                noiseFloor = min(rms, 0.008)
                hasNoiseFloor = true
            } else if rms < noiseFloor {
                noiseFloor = noiseFloor * 0.75 + rms * 0.25
            } else {
                noiseFloor = min(0.008, noiseFloor + (rms - noiseFloor) * 0.004)
            }
        }

        // Adapt the pause threshold to both very soft inputs and recordings with
        // subtle background music or room tone, while keeping it below active speech.
        let threshold: Float
        if speechPeak < 0.003 {
            threshold = min(0.0015, max(0.00001, speechPeak * 0.08))
        } else {
            let adaptiveFloor = max(0.0015, min(0.008, noiseFloor * 1.8))
            threshold = min(speechPeak * 0.10, adaptiveFloor)
        }

        quietFrames = rms < threshold ? quietFrames + frame.count : 0

        // Require a real inter-phrase pause (>= 250–350 ms) so stop-consonant
        // closures (40–80 ms) inside words never trigger a boundary.
        let pause = uncommittedCount > 4 * Self.sampleRate ? 4_000 : 5_600
        if quietFrames >= pause, uncommittedCount > 0 {
            return takeFinal()
        }

        if uncommittedCount >= Self.continuousTriggerSamples || samples.count >= Self.maxWindowSamples {
            let window = Window(
                samples: samples,
                firstFrame: bufferStartFrame,
                commitStartFrame: committedFrame,
                isFinalBoundary: false
            )
            // If a standalone caller never calls `advance(to:)`, advance on the next
            // append leaving rightContextSamples uncommitted.
            pendingAutoAdvanceFrame = max(committedFrame + Self.sampleRate, endFrame - Self.rightContextSamples)
            return window
        }
        return nil
    }

    /// Advances the committed boundary after a continuous-speech window has chosen
    /// its word-aligned commit point, preserving left acoustic context.
    mutating func advance(to frame: Int, keepLeftContext: Bool = true) {
        pendingAutoAdvanceFrame = nil
        let clamped = min(max(frame, committedFrame), endFrame)
        committedFrame = clamped
        let desiredStart = keepLeftContext ? max(bufferStartFrame, clamped - Self.leftContextSamples) : clamped
        let drop = min(samples.count, max(0, desiredStart - bufferStartFrame))
        if drop > 0 {
            samples.removeFirst(drop)
            bufferStartFrame += drop
        }
        if samples.isEmpty {
            speechPeak = 0
            quietFrames = 0
        } else {
            quietFrames = min(quietFrames, uncommittedCount)
        }
    }

    mutating func flush() -> Window? {
        if let autoAdvance = pendingAutoAdvanceFrame {
            advance(to: autoAdvance, keepLeftContext: true)
        }
        guard uncommittedCount > 0 else { return nil }
        return takeFinal()
    }

    private mutating func takeFinal() -> Window {
        pendingAutoAdvanceFrame = nil
        let window = Window(
            samples: samples,
            firstFrame: bufferStartFrame,
            commitStartFrame: committedFrame,
            isFinalBoundary: true
        )
        let newEnd = endFrame
        samples.removeAll(keepingCapacity: true)
        bufferStartFrame = newEnd
        committedFrame = newEnd
        speechPeak = 0
        quietFrames = 0
        return window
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

    /// Commits recognized words for `window`. When `words` are already in global
    /// time (overlapping windows), pass `commitThrough` and `alreadyGlobalTimes: true`.
    /// Also supports the direct single-window signature used by tests.
    mutating func commit(_ window: SpeechWindows.Window, words: [TimedWord], silent: Bool) -> [LiveTranscriptionEvent] {
        let timed = words.map {
            TimedWord(text: $0.text, start: window.start + $0.start,
                      end: window.start + $0.end, confidence: $0.confidence)
        }
        let missedRanges = (timed.isEmpty && !silent) ? [window.commitStart ..< window.end] : []
        return commitGlobal(words: timed, commitStart: window.commitStart, commitEnd: window.end, missedRanges: missedRanges)
    }

    mutating func commitGlobal(
        words: [TimedWord],
        commitStart: Double,
        commitEnd: Double,
        missedRanges: [Range<Double>] = []
    ) -> [LiveTranscriptionEvent] {
        var output: [LiveTranscriptionEvent] = []
        if let first = words.first, let last = words.last {
            let scores = words.compactMap(\.confidence)
            let cleanedText = words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedText.isEmpty {
                output.append(LiveTranscriptionEvent(
                    text: cleanedText,
                    startTime: first.start,
                    endTime: last.end,
                    isFinal: true,
                    confidence: scores.isEmpty ? nil : scores.reduce(0, +) / Double(scores.count),
                    words: words,
                    utterance: utterance,
                    engine: .parakeet
                ))
            }
        }
        for range in missedRanges where range.upperBound > range.lowerBound {
            output += backup.compactMap { clipped($0, to: range, number: utterance) }
            missed.append(range)
        }
        missed.removeAll { $0.upperBound < commitEnd - 120 }

        let hadPreview = !backup.isEmpty || partial != nil
        if hadPreview && output.isEmpty {
            output.append(LiveTranscriptionEvent(text: "", startTime: commitStart, endTime: commitEnd,
                                                 isFinal: false, confidence: nil, utterance: utterance))
        }
        through = max(through, commitEnd)
        previewThrough = max(previewThrough, through)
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

/// Pure seam reconciliation, safe commit selection, and speech-gap helpers for
/// overlapping Parakeet windows. Separated for direct unit testing.
enum ParakeetSeam {
    static func normalized(_ text: String) -> String {
        var out = ""
        for ch in text.lowercased() where ch != "'" && ch != "’" {
            if ch.isLetter || ch.isNumber { out.append(ch) }
        }
        return out
    }

    static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return last == "." || last == "?" || last == "!" || last == "。" || last == "？" || last == "！"
    }

    /// Removes words from a re-decoded overlapping window that belong to the
    /// already-committed left context, matching both lexical overlap and audio time
    /// so boundary words are neither duplicated nor dropped.
    static func trimOverlap(
        newWords: [TimedWord],
        committedTail: [TimedWord],
        commitStart: Double
    ) -> [TimedWord] {
        guard !newWords.isEmpty else { return [] }
        var startIdx = 0

        let tailNorm = committedTail.map { normalized($0.text) }
        if let lastCommitted = committedTail.last, !tailNorm.isEmpty {
            let newNorm = newWords.map { normalized($0.text) }
            // Look for the longest suffix of committedTail (up to 6 words) that
            // aligns with newWords around the commitStart boundary.
            let maxK = min(6, tailNorm.count)
            outer: for k in stride(from: maxK, through: 1, by: -1) {
                let suffix = Array(tailNorm.suffix(k))
                guard suffix.allSatisfy({ !$0.isEmpty }) else { continue }
                let maxStart = newWords.count - k
                guard maxStart >= 0 else { continue }
                for pos in 0...maxStart {
                    let matchedEndWord = newWords[pos + k - 1]
                    // Must stay near the seam in audio time so a later genuine repeat is preserved.
                    guard matchedEndWord.start <= commitStart + 0.55 else { break }
                    if Array(newNorm[pos..<(pos + k)]) == suffix,
                       abs(matchedEndWord.start - lastCommitted.start) <= 0.65
                        || matchedEndWord.start <= lastCommitted.end + 0.30 {
                        startIdx = pos + k
                        break outer
                    }
                }
            }
        }

        // Also advance past any residual left-context words before commitStart
        // (e.g. if the two windows spelled the boundary word slightly differently).
        let lastCommittedEnd = committedTail.last?.end ?? commitStart
        while startIdx < newWords.count {
            let w = newWords[startIdx]
            let mid = (w.start + w.end) / 2
            let overlap = max(0, min(w.end, lastCommittedEnd) - max(w.start, committedTail.last?.start ?? commitStart))
            let dur = max(0.01, w.end - w.start)
            if mid < commitStart - 0.04 || (overlap / dur > 0.55 && w.start < commitStart + 0.15) {
                startIdx += 1
            } else {
                break
            }
        }

        guard startIdx < newWords.count else { return [] }
        var result = Array(newWords[startIdx...])
        // Ensure the first word of a new emission has no leading space.
        if let first = result.first, first.text.first?.isWhitespace == true {
            result[0] = TimedWord(
                text: first.text.trimmingCharacters(in: .whitespaces),
                start: first.start,
                end: first.end,
                confidence: first.confidence
            )
        }
        return result
    }

    /// Picks a clean commit prefix from `words` during continuous speech, leaving
    /// enough right acoustic context uncommitted so the trailing word is never
    /// truncated or hallucinated.
    static func selectCommit(
        from words: [TimedWord],
        commitStart: Double,
        windowEnd: Double,
        sentenceGuard: Double = 1.4,
        wordGuard: Double = 1.8
    ) -> (committed: [TimedWord], commitEnd: Double) {
        let wordCeiling = windowEnd - wordGuard
        let sentenceCeiling = windowEnd - sentenceGuard
        guard !words.isEmpty else {
            return ([], max(commitStart + 1.0, wordCeiling))
        }

        // 1. Prefer the last sentence-ending word with >= sentenceGuard right context
        //    that still advances the timeline meaningfully (>= 2 s).
        if let sentenceIdx = words.lastIndex(where: {
            endsSentence($0.text) && $0.end <= sentenceCeiling && $0.end >= commitStart + 2.0
        }) {
            return split(words, through: sentenceIdx, fallbackCeiling: sentenceCeiling)
        }

        // 2. Otherwise prefer the largest inter-word pause (>= 120 ms) in the safe interior.
        var bestPauseIdx: Int?
        var bestPauseGap = 0.12
        for i in 0..<(words.count - 1) where words[i].end <= wordCeiling && words[i].end >= commitStart + 3.0 {
            let gap = words[i + 1].start - words[i].end
            if gap >= bestPauseGap {
                bestPauseGap = gap
                bestPauseIdx = i
            }
        }
        if let pauseIdx = bestPauseIdx {
            return split(words, through: pauseIdx, fallbackCeiling: wordCeiling)
        }

        // 3. Fallback: last complete word ending before wordCeiling.
        if let lastSafe = words.lastIndex(where: { $0.end <= wordCeiling }) {
            return split(words, through: lastSafe, fallbackCeiling: wordCeiling)
        }

        // Every decoded word sits inside the right-context guard (e.g. long leading silence or blank-out).
        return ([], max(commitStart + 1.0, wordCeiling))
    }

    private static func split(_ words: [TimedWord], through idx: Int, fallbackCeiling: Double) -> ([TimedWord], Double) {
        let committed = Array(words[0...idx])
        let commitEnd: Double
        if idx + 1 < words.count {
            let nextStart = words[idx + 1].start
            commitEnd = max(committed.last!.end, (committed.last!.end + nextStart) / 2)
        } else {
            commitEnd = min(fallbackCeiling, committed.last!.end + 0.08)
        }
        return (committed, commitEnd)
    }

    /// Computes RMS and peak 40 ms frame RMS over `[start, end)` inside `window`.
    static func energy(in window: SpeechWindows.Window, from start: Double, to end: Double) -> (rms: Float, peakFrameRMS: Float) {
        let lo = max(0, Int(((start - window.start) * Double(SpeechWindows.sampleRate)).rounded()))
        let hi = min(window.samples.count, Int(((end - window.start) * Double(SpeechWindows.sampleRate)).rounded()))
        guard hi > lo else { return (0, 0) }
        var totalRMS: Float = 0
        window.samples.withUnsafeBufferPointer { buf in
            vDSP_rmsqv(buf.baseAddress! + lo, 1, &totalRMS, vDSP_Length(hi - lo))
        }
        let step = 640
        var peak: Float = totalRMS
        window.samples.withUnsafeBufferPointer { buf in
            var pos = lo
            while pos + step <= hi {
                var frameRMS: Float = 0
                vDSP_rmsqv(buf.baseAddress! + pos, 1, &frameRMS, vDSP_Length(step))
                if frameRMS > peak { peak = frameRMS }
                pos += step
            }
        }
        return (totalRMS, peak)
    }

    /// Finds speech-bearing spans (>= 2.8 s) inside `[start, end)` that produced zero words
    /// (Parakeet TDT v3/ultra occasional blank-run cuts).
    static func blankSpeechGaps(
        in window: SpeechWindows.Window,
        words: [TimedWord],
        from start: Double,
        to end: Double,
        minGapSeconds: Double = 2.8
    ) -> [Range<Double>] {
        guard end - start >= minGapSeconds else { return [] }
        var candidates: [Range<Double>] = []
        var cursor = start
        for w in words {
            if w.start - cursor >= minGapSeconds {
                candidates.append(cursor ..< w.start)
            }
            cursor = max(cursor, w.end)
        }
        if end - cursor >= minGapSeconds {
            candidates.append(cursor ..< end)
        }
        return candidates.filter { gap in
            let stats = energy(in: window, from: gap.lowerBound, to: gap.upperBound)
            return stats.rms >= 0.005 && stats.peakFrameRMS >= 0.015
        }
    }

    /// Drops very short, low-confidence noise hallucinations produced on quiet ambient audio.
    static func isQuietNoiseHallucination(_ words: [TimedWord], in window: SpeechWindows.Window, from start: Double, to end: Double) -> Bool {
        guard !words.isEmpty, words.count <= 2 else { return false }
        let scores = words.compactMap(\.confidence)
        guard !scores.isEmpty else { return false }
        let meanConf = scores.reduce(0, +) / Double(scores.count)
        guard meanConf < 0.52 else { return false }
        let stats = energy(in: window, from: start, to: end)
        return stats.peakFrameRMS < 0.003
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
            var committedTail: [TimedWord] = []

            func decodeGlobal(_ samples: [Float], origin: Double) async throws -> [TimedWord] {
                try await decode(samples).map {
                    TimedWord(text: $0.text, start: origin + $0.start, end: origin + $0.end, confidence: $0.confidence)
                }
            }

            /// Retry once on a transient decode glitch before failing over to Apple Speech.
            func decodeGlobalWithRetry(_ samples: [Float], origin: Double) async throws -> [TimedWord] {
                do {
                    return try await decodeGlobal(samples, origin: origin)
                } catch {
                    return try await decodeGlobal(samples, origin: origin)
                }
            }

            /// Retries a speech-bearing blank gap using a shifted sub-window cut so
            /// Parakeet TDT's knife-edge blank cuts recover without losing seconds of speech.
            func recoverBlankGap(_ gap: Range<Double>, in window: SpeechWindows.Window) async throws -> [TimedWord] {
                let shift = 0.36
                let subStart = max(window.start, gap.lowerBound - shift)
                let subEnd = min(window.end, gap.upperBound + shift)
                let lo = max(0, Int(((subStart - window.start) * Double(SpeechWindows.sampleRate)).rounded()))
                let hi = min(window.samples.count, Int(((subEnd - window.start) * Double(SpeechWindows.sampleRate)).rounded()))
                guard hi - lo >= 16_000 else { return [] }
                var slice = Array(window.samples[lo..<hi])
                var origin = window.start + Double(lo) / Double(SpeechWindows.sampleRate)
                // If the gap spans the whole window, prepend 240 ms of silence (3 encoder frames)
                // so the retry sees a shifted frame grid instead of repeating the exact same cut.
                if lo == 0 && hi == window.samples.count {
                    let pad = 3_840
                    slice = [Float](repeating: 0, count: pad) + slice
                    origin -= Double(pad) / Double(SpeechWindows.sampleRate)
                }
                let recovered = try await decodeGlobalWithRetry(slice, origin: origin)
                return recovered.filter {
                    let mid = ($0.start + $0.end) / 2
                    return mid >= gap.lowerBound - 0.12 && mid <= gap.upperBound + 0.12
                }
            }

            func recognize(_ window: SpeechWindows.Window) async {
                let uncommittedStartIdx = max(0, window.commitStartFrame - window.firstFrame)
                let uncommittedSlice = window.samples[min(uncommittedStartIdx, window.samples.count)...]
                let silent = !uncommittedSlice.contains { abs($0) > 0.00001 }
                do {
                    var globalWords = silent ? [] : try await decodeGlobalWithRetry(window.samples, origin: window.start)
                    let hasLeftOverlap = window.commitStartFrame > window.firstFrame
                    if hasLeftOverlap {
                        globalWords = ParakeetSeam.trimOverlap(
                            newWords: globalWords,
                            committedTail: committedTail,
                            commitStart: window.commitStart
                        )
                    }

                    var committed: [TimedWord]
                    var commitEnd: Double
                    if window.isFinalBoundary {
                        committed = globalWords
                        commitEnd = window.end
                    } else {
                        let selection = ParakeetSeam.selectCommit(
                            from: globalWords,
                            commitStart: window.commitStart,
                            windowEnd: window.end
                        )
                        committed = selection.committed
                        commitEnd = selection.commitEnd
                    }

                    // Detect and recover multi-second speech blank-outs inside [commitStart, commitEnd).
                    var missedRanges: [Range<Double>] = []
                    if !silent {
                        let gaps = ParakeetSeam.blankSpeechGaps(
                            in: window,
                            words: committed,
                            from: window.commitStart,
                            to: commitEnd
                        )
                        if !gaps.isEmpty {
                            var spliced = committed
                            for gap in gaps.prefix(2) {
                                let recovered = (try? await recoverBlankGap(gap, in: window)) ?? []
                                if !recovered.isEmpty {
                                    spliced.append(contentsOf: recovered)
                                } else {
                                    missedRanges.append(gap)
                                }
                            }
                            if spliced.count != committed.count {
                                spliced.sort { $0.start < $1.start }
                                // Normalize leading spaces after splicing.
                                committed = spliced.enumerated().map { idx, w in
                                    let trimmed = w.text.trimmingCharacters(in: .whitespaces)
                                    return TimedWord(
                                        text: (idx == 0 ? "" : " ") + trimmed,
                                        start: w.start,
                                        end: w.end,
                                        confidence: w.confidence
                                    )
                                }
                            }
                        } else if committed.isEmpty {
                            // Empty decode on shorter active speech (e.g. 1–2.8 s) still falls back to Apple,
                            // while quiet ambient noise (peak RMS < 0.004) must not invite Apple hallucinations.
                            let stats = ParakeetSeam.energy(in: window, from: window.commitStart, to: commitEnd)
                            if stats.peakFrameRMS >= 0.004 {
                                missedRanges.append(window.commitStart ..< commitEnd)
                            }
                        }
                    }

                    if ParakeetSeam.isQuietNoiseHallucination(committed, in: window, from: window.commitStart, to: commitEnd) {
                        committed = []
                    }

                    if !window.isFinalBoundary {
                        let commitEndFrame = Int((commitEnd * Double(SpeechWindows.sampleRate)).rounded())
                        audio.advance(to: commitEndFrame, keepLeftContext: true)
                    }

                    if !committed.isEmpty {
                        committedTail = Array((committedTail + committed).suffix(6))
                    }
                    if window.isFinalBoundary {
                        committedTail.removeAll(keepingCapacity: true)
                    }

                    for event in transcript.commitGlobal(
                        words: committed,
                        commitStart: window.commitStart,
                        commitEnd: commitEnd,
                        missedRanges: missedRanges
                    ) {
                        onEvent(event)
                    }
                    onProgress(commitEnd)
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
