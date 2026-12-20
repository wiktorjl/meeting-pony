@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

/// A recognized token (usually a word, with its leading space/punctuation) and its audio time range.
struct TimedWord: Sendable, Equatable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
    var confidence: Double? = nil
}

struct LiveTranscriptionEvent: Sendable {
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let isFinal: Bool
    let confidence: Double?
    /// Word timings for speaker attribution and trimming overlapping previews.
    var words: [TimedWord] = []
    var emittedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    /// Numbers the sentences on this input. Live text carries the sentence it belongs to,
    /// and a final carries the sentence it completes, whichever recognizer produced it.
    var utterance = 0
    enum Engine: Sendable { case apple, parakeet }
    var engine: Engine = .apple
}

/// Dictation normally leads Speech by several words. Compare their audio positions so
/// Speech can fill in when dictation is missing, stalled or still on the last sentence.
struct LiveResultFilter {
    enum Engine { case dictation, speech }

    private(set) var finalizedThrough: TimeInterval = 0
    /// The sentence that live text currently belongs to.
    private(set) var utterance = 0
    private var dictationEnd: TimeInterval?
    private var lastEnd: TimeInterval = 0
    private var lastText = ""

    /// Commits a sentence and returns its number. Later live text belongs to the next one.
    @discardableResult
    mutating func finalize(through end: TimeInterval) -> Int {
        finalizedThrough = max(finalizedThrough, end)
        // Dictation may already be almost a second into the next sentence.
        // Keep its progress so Speech doesn't replay that sentence word by word.
        lastEnd = finalizedThrough
        lastText = ""
        utterance += 1
        return utterance - 1
    }

    mutating func accept(_ text: String, from engine: Engine, start: TimeInterval, end: TimeInterval) -> Bool {
        // The two recognizers can disagree slightly on the boundary. Reject old
        // dictation spanning a committed sentence until its analyzer has realigned.
        guard !text.isEmpty, end > finalizedThrough, end >= lastEnd,
              start >= finalizedThrough - 0.35 else { return false }
        if engine == .speech, let dictationEnd, end < dictationEnd + 0.5 { return false }
        if engine == .dictation { dictationEnd = end }
        guard text != lastText else { return false }
        lastEnd = end
        lastText = text
        return true
    }
}

enum LiveTranscriberError: LocalizedError {
    case unsupportedLocale(String)
    case switchingToApple
    case noRecognizer

    var errorDescription: String? {
        switch self {
        case .switchingToApple:
            return "Parakeet Ultra is unavailable. Continuing with Apple Speech."
        case .noRecognizer:
            return "Both transcription engines stopped. Stop the recording and try again."
        case .unsupportedLocale(let localeID):
            let name = SupportedSpeechLanguage.fullDisplayName(for: localeID)
            return "On-device speech recognition isn’t supported for \(name) on this Mac."
        }
    }
}

/// Both engines get the same 16 kHz audio. Ultra owns final sentences when
/// available. Apple's live analyzers provide previews and a hot fallback.
final class LiveTranscriber: @unchecked Sendable {
    private var parakeet: ParakeetStream?
    private var parakeetThrough: Double?
    var usesParakeet: Bool { stateLock.withLock { parakeetThrough != nil } }

    private var analyzer: SpeechAnalyzer?
    /// Separate analyzer for live dictation, so re-aligning it never cuts SpeechTranscriber's sentences.
    private var dictationAnalyzer: SpeechAnalyzer?
    private var dictationContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var dictationTranscriber: DictationTranscriber?
    private var speechTranscriber: SpeechTranscriber?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var dictationResultsTask: Task<Void, Never>?
    private var speechResultsTask: Task<Void, Never>?

    private var analyzerFormat: AVAudioFormat?
    private let stateLock = NSLock()
    private var pendingSamples: [Float] = []
    private let chunkFrameCount = 640 // 40 ms @ 16 kHz for minimum latency
    private var isStopped = false
    /// Keep the mapping for late finals from before a pause too.
    private var clock: [(start: Double, origin: Double)] = []
    private var needsOrigin = true
    private var receivedFrames: Int64 = 0
    /// Start of the primary analyzer's volatile range: everything before it is final. It also
    /// advances through silence. (The range's end only shows how much input the analyzer has taken.)
    private var appleFinalizedThrough: TimeInterval = 0
    private var appleEnded = false

    private var liveResults = LiveResultFilter()

    /// Audio time (seconds) the sentence recognizer has finished with, or unlimited once it stops.
    var finalizedThrough: TimeInterval {
        stateLock.withLock { parakeetThrough ?? (appleEnded ? .infinity : appleFinalizedThrough) }
    }

    /// - Parameter liveDictation: Also run the low-latency dictation analyzer for live captions.
    ///   Only worth it in real time; a file read at full speed would just do the recognition twice.
    func start(
        localeIdentifier: String = "en_US",
        farField: Bool = false,
        liveDictation: Bool = true,
        hints: [String] = [],
        preferParakeet: Bool = true,
        onEvent: @escaping @Sendable (LiveTranscriptionEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        await stopAndFinalize()
        resetStateForStart()
        if preferParakeet, let language = ParakeetModel.language(for: localeIdentifier), ParakeetModel.installed {
            do {
                let decoder = try await ParakeetModel.shared.decoder(for: language)
                try Task.checkCancellation()
                stateLock.withLock { parakeetThrough = 0 }
                parakeet = ParakeetStream(decode: decoder, onEvent: onEvent, onProgress: { [weak self] time in
                    self?.stateLock.withLock { self?.parakeetThrough = time }
                }, onFailure: { [weak self] in
                    guard let self else { return }
                    let unavailable = self.stateLock.withLock {
                        self.parakeetThrough = nil
                        return self.appleEnded && !self.isStopped
                    }
                    onError(unavailable ? LiveTranscriberError.noRecognizer : LiveTranscriberError.switchingToApple)
                })
            } catch {
                try Task.checkCancellation()
                onError(LiveTranscriberError.switchingToApple)
            }
        }

        let primary = parakeet
        do {
            try await startApple(localeIdentifier: localeIdentifier, farField: farField,
                                 liveDictation: liveDictation, hints: hints,
                                 onEvent: { event in
                                     if let primary { primary.apple(event) } else { onEvent(event) }
                                 },
                                 onError: { [weak self] error in
                                     if self?.usesParakeet != true { onError(error) }
                                 })
        } catch {
            try Task.checkCancellation()
            guard primary != nil else { throw error }
            // Missing Apple language assets must not prevent local Ultra recognition.
            markAppleEnded()
            PerfLog.shared.log("APPLE_PREVIEW_UNAVAILABLE")
        }
    }

    private func startApple(
        localeIdentifier: String, farField: Bool, liveDictation: Bool, hints: [String],
        onEvent: @escaping @Sendable (LiveTranscriptionEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        let requestedLocale = Locale(identifier: localeIdentifier)
        let resolvedSpeechLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
        let resolvedDictLocale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale)

        let candidateSpeech: SpeechTranscriber? = resolvedSpeechLocale.map {
            SpeechTranscriber(
                locale: $0,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange, .transcriptionConfidence]
            )
        }

        let dHints: Set<DictationTranscriber.ContentHint> = farField ? [.farField] : []
        let candidateDict: DictationTranscriber? = (resolvedDictLocale ?? resolvedSpeechLocale).map {
            DictationTranscriber(
                locale: $0,
                contentHints: dHints,
                transcriptionOptions: [.punctuation],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: [.audioTimeRange, .transcriptionConfidence]
            )
        }

        let speechStatus: AssetInventory.Status = if let candidateSpeech {
            await AssetInventory.status(forModules: [candidateSpeech])
        } else {
            .unsupported
        }
        let dictStatus: AssetInventory.Status = if let candidateDict {
            await AssetInventory.status(forModules: [candidateDict])
        } else {
            .unsupported
        }

        let useSpeech = usesParakeet ? speechStatus == .installed : speechStatus != .unsupported
        let useDictation = usesParakeet ? dictStatus == .installed : dictStatus != .unsupported

        guard useSpeech || useDictation else {
            throw LiveTranscriberError.unsupportedLocale(localeIdentifier)
        }

        if useSpeech, let sTranscriber = candidateSpeech {
            if speechStatus != .installed {
                if let req = try await AssetInventory.assetInstallationRequest(supporting: [sTranscriber]) {
                    try await req.downloadAndInstall()
                }
            }
            let runLiveDictation = liveDictation && useDictation
            var activeModules: [any SpeechModule] = [sTranscriber]
            if runLiveDictation, let dTranscriber = candidateDict {
                activeModules.insert(dTranscriber, at: 0)
            }

            let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: activeModules)
                ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
            self.analyzerFormat = bestFormat

            let speechAnalyzer = SpeechAnalyzer(modules: [sTranscriber])
            await Self.configureContext(speechAnalyzer, hints: hints)
            await trackProgress(of: speechAnalyzer)
            try await speechAnalyzer.prepareToAnalyze(in: bestFormat)

            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
            self.speechTranscriber = sTranscriber
            self.analyzer = speechAnalyzer
            self.inputContinuation = continuation

            // This second analyzer is an optimization. Its assets or startup can
            // fail independently of the primary recognizer (e.g. on a second input).
            if runLiveDictation, let dTranscriber = candidateDict {
                do {
                    if dictStatus != .installed,
                       let request = try await AssetInventory.assetInstallationRequest(supporting: [dTranscriber]) {
                        try await request.downloadAndInstall()
                    }
                    try await startLiveDictation(dTranscriber, format: bestFormat, hints: hints, onEvent: onEvent)
                } catch {
                    try Task.checkCancellation()
                    PerfLog.shared.log("LIVE_DICTATION_UNAVAILABLE")
                }
            }

            // Only Speech supplies Apple finals when both Apple analyzers run.
            let dictAnalyzer = dictationAnalyzer
            self.speechResultsTask = Task { [weak self] in
                do {
                    for try await result in sTranscriber.results {
                        guard let self else { break }
                        let rawText = String(result.text.characters)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rawText.isEmpty else { continue }

                        let range = result.range
                        let startSec = max(0, CMTimeGetSeconds(range.start))
                        let durationSec = max(0, CMTimeGetSeconds(range.duration))
                        let endSec = startSec + max(0.25, durationSec)

                        if result.isFinal {
                            let (words, avgConf) = Self.extractTimedWords(from: result.text, fallbackStart: startSec)

                            let utterance = self.stateLock.withLock { self.liveResults.finalize(through: endSec) }
                            self.noteFinalized(through: startSec + durationSec)
                            if let dictAnalyzer, endSec.isFinite {
                                // Re-align DictationTranscriber so its live text restarts after this sentence
                                let through = CMTime(seconds: endSec, preferredTimescale: 16_000)
                                Task { try? await dictAnalyzer.finalize(through: through) }
                            }
                            onEvent(
                                LiveTranscriptionEvent(
                                    text: rawText,
                                    startTime: startSec.isFinite ? startSec : 0,
                                    endTime: endSec.isFinite ? endSec : 0.5,
                                    isFinal: true,
                                    confidence: avgConf,
                                    words: words,
                                    utterance: utterance
                                )
                            )
                        } else {
                            self.emitLive(result.text, from: .speech, start: startSec, end: endSec, onEvent: onEvent)
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        onError(error)
                    }
                }
                self?.markAppleEnded()
            }

            try await speechAnalyzer.start(inputSequence: stream)
        } else if let dTranscriber = candidateDict {
            // DictationTranscriber-only path (e.g. Polish, Dutch, Russian, Turkish, etc.)
            if dictStatus != .installed {
                if let req = try await AssetInventory.assetInstallationRequest(supporting: [dTranscriber]) {
                    try await req.downloadAndInstall()
                }
            }

            let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [dTranscriber])
                ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
            self.analyzerFormat = bestFormat

            let primaryAnalyzer = SpeechAnalyzer(modules: [dTranscriber])
            await Self.configureContext(primaryAnalyzer, hints: hints)
            await trackProgress(of: primaryAnalyzer)
            try await primaryAnalyzer.prepareToAnalyze(in: bestFormat)

            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
            self.speechTranscriber = nil
            self.dictationTranscriber = dTranscriber
            self.analyzer = primaryAnalyzer
            self.dictationAnalyzer = nil
            self.dictationContinuation = nil
            self.inputContinuation = continuation

            self.speechResultsTask = Task { [weak self] in
                do {
                    for try await result in dTranscriber.results {
                        guard let self else { break }
                        let rawText = String(result.text.characters)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rawText.isEmpty else { continue }

                        let range = result.range
                        let startSec = max(0, CMTimeGetSeconds(range.start))
                        let durationSec = max(0, CMTimeGetSeconds(range.duration))
                        let endSec = startSec + max(0.25, durationSec)

                        if result.isFinal {
                            let (words, avgConf) = Self.extractTimedWords(from: result.text, fallbackStart: startSec)
                            let utterance = self.stateLock.withLock { self.liveResults.finalize(through: endSec) }
                            self.noteFinalized(through: startSec + durationSec)
                            onEvent(
                                LiveTranscriptionEvent(
                                    text: rawText,
                                    startTime: startSec.isFinite ? startSec : 0,
                                    endTime: endSec.isFinite ? endSec : 0.5,
                                    isFinal: true,
                                    confidence: avgConf,
                                    words: words,
                                    utterance: utterance
                                )
                            )
                        } else {
                            self.emitLive(result.text, from: .dictation, start: startSec, end: endSec, onEvent: onEvent)
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        onError(error)
                    }
                }
                self?.markAppleEnded()
            }

            try await primaryAnalyzer.start(inputSequence: stream)
        }
    }

    /// Progress comes from the volatile range, which also moves through silence, and from each
    /// finished sentence in case a recognizer reports no range.
    private func trackProgress(of analyzer: SpeechAnalyzer) async {
        await analyzer.setVolatileRangeChangedHandler { [weak self] range, _, _ in
            self?.noteFinalized(through: CMTimeGetSeconds(range.start))
        }
    }

    private func noteFinalized(through seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        stateLock.withLock { appleFinalizedThrough = max(appleFinalizedThrough, seconds) }
    }

    private func markAppleEnded() {
        stateLock.withLock { appleEnded = true }
    }

    static func configureContext(_ analyzer: SpeechAnalyzer, hints: [String]) async {
        guard !hints.isEmpty else { return }
        let context = AnalysisContext()
        context.contextualStrings[.general] = hints
        try? await analyzer.setContext(context)
    }

    private func startLiveDictation(
        _ transcriber: DictationTranscriber,
        format: AVAudioFormat,
        hints: [String],
        onEvent: @escaping @Sendable (LiveTranscriptionEvent) -> Void
    ) async throws {
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        await Self.configureContext(analyzer, hints: hints)
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        try await analyzer.start(inputSequence: stream)
        dictationAnalyzer = analyzer
        dictationTranscriber = transcriber
        dictationContinuation = continuation
        dictationResultsTask = Task { [weak self] in
            defer { continuation.finish() }
            do {
                for try await result in transcriber.results where !result.isFinal {
                    guard let self else { break }
                    self.emitLive(result.text, from: .dictation,
                                  start: CMTimeGetSeconds(result.range.start),
                                  end: CMTimeGetSeconds(CMTimeRangeGetEnd(result.range)), onEvent: onEvent)
                }
            } catch {
                if !Task.isCancelled && !(error is CancellationError) {
                    PerfLog.shared.log("LIVE_DICTATION_ENDED")
                }
            }
        }
    }

    /// Accepts 16 kHz Float32 mono buffers, batches into 40 ms chunks,
    /// and converts directly to SpeechAnalyzer's native 16 kHz Int16 format.
    /// - Parameter hostTime: When the buffer's first sample was captured (`systemUptime` clock).
    ///   Without it, the buffer is taken to have just ended.
    func appendBuffer(_ buffer: AVAudioPCMBuffer, capturedAt hostTime: TimeInterval? = nil) {
        guard let src = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        stateLock.lock()
        guard !isStopped else {
            stateLock.unlock()
            return
        }
        let primary = parakeet, continuation = inputContinuation, targetFormat = analyzerFormat
        let dictContinuation = dictationContinuation
        if needsOrigin {
            let bufferStart = hostTime ?? ProcessInfo.processInfo.systemUptime - Double(count) / 16_000
            let start = Double(receivedFrames) / 16_000
            clock.append((start, bufferStart - start))
            needsOrigin = false
        }
        receivedFrames += Int64(count)

        pendingSamples.append(contentsOf: UnsafeBufferPointer(start: src, count: count))

        var readyChunks: [[Float]] = []
        while pendingSamples.count >= chunkFrameCount {
            readyChunks.append(Array(pendingSamples.prefix(chunkFrameCount)))
            pendingSamples.removeFirst(chunkFrameCount)
        }
        stateLock.unlock()

        for chunk in readyChunks {
            primary?.append(chunk)
            guard let targetFormat, let continuation else { continue }
            if let pcm = Self.makeAnalyzerBuffer(from16kFloat: chunk, targetFormat: targetFormat) {
                continuation.yield(AnalyzerInput(buffer: pcm))
            }
            if let dictContinuation, let pcm = Self.makeAnalyzerBuffer(from16kFloat: chunk, targetFormat: targetFormat) {
                dictContinuation.yield(AnalyzerInput(buffer: pcm))
            }
        }
    }

    /// Drain even a short reply, keeping both streams open for Resume.
    func pause() {
        let frames = stateLock.withLock {
            if !pendingSamples.isEmpty {
                parakeet?.append(pendingSamples)
                if let analyzerFormat, let pcm = Self.makeAnalyzerBuffer(from16kFloat: pendingSamples, targetFormat: analyzerFormat) {
                    inputContinuation?.yield(AnalyzerInput(buffer: pcm))
                }
                pendingSamples.removeAll(keepingCapacity: true)
            }
            parakeet?.flush()
            return receivedFrames
        }
        guard frames > 0, let analyzer else { return }
        let boundary = CMTime(value: frames, timescale: 16_000)
        Task { try? await analyzer.finalize(through: boundary) }
    }

    /// The first buffer after a pause establishes the new mapping for mic echo detection.
    func resume() {
        stateLock.withLock { needsOrigin = true }
    }

    /// Flushes remaining buffered samples and finalizes remaining speech cleanly.
    func stopAndFinalize() async {
        let (alreadyStopped, remaining, targetFormat, continuation) = beginStop()
        guard !alreadyStopped else { return }

        if !remaining.isEmpty { parakeet?.append(remaining) }
        if !remaining.isEmpty, let targetFormat, let continuation,
           let pcm = Self.makeAnalyzerBuffer(from16kFloat: remaining, targetFormat: targetFormat) {
            continuation.yield(AnalyzerInput(buffer: pcm))
        }

        continuation?.finish()
        let (dictContinuation, dictAnalyzer) = stateLock.withLock {
            defer {
                dictationContinuation = nil
                dictationAnalyzer = nil
            }
            return (dictationContinuation, dictationAnalyzer)
        }
        dictContinuation?.finish()
        // Live captions are no longer needed once we stop; the sentence engine produces the final text
        await dictAnalyzer?.cancelAndFinishNow()

        if let analyzer {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }

        if let task = speechResultsTask {
            await task.value
        }
        dictationResultsTask?.cancel()
        if let dTask = dictationResultsTask {
            await dTask.value
        }

        await parakeet?.finish()
        stateLock.withLock {
            parakeet = nil
            parakeetThrough = nil
        }
        speechResultsTask = nil
        dictationResultsTask = nil
        analyzer = nil
        speechTranscriber = nil
        dictationTranscriber = nil
    }

    /// Maps a time in this transcriber's audio stream to host uptime (nil before audio arrives).
    func uptime(forAudioTime t: TimeInterval) -> TimeInterval? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (clock.last { $0.start <= t } ?? clock.first).map { $0.origin + t }
    }

    // MARK: - Live Text Alignment

    private static func extractTimedWords(
        from text: AttributedString,
        fallbackStart: TimeInterval
    ) -> (words: [TimedWord], avgConfidence: Double?) {
        var confSum = 0.0
        var confCount = 0
        var words: [TimedWord] = []
        for run in text.runs {
            if let c = run.transcriptionConfidence {
                confSum += c
                confCount += 1
            }
            let piece = String(text[run.range].characters)
            if let tr = run.audioTimeRange {
                let ws = CMTimeGetSeconds(tr.start)
                let we = CMTimeGetSeconds(CMTimeRangeGetEnd(tr))
                if ws.isFinite, we.isFinite {
                    words.append(TimedWord(text: piece, start: ws, end: max(we, ws + 0.02), confidence: run.transcriptionConfidence))
                    continue
                }
            }
            // Untimed text (spaces/punctuation): attach to the previous word
            if let last = words.popLast() {
                words.append(TimedWord(text: last.text + piece, start: last.start, end: last.end, confidence: last.confidence))
            } else if !piece.trimmingCharacters(in: .whitespaces).isEmpty {
                words.append(TimedWord(text: piece, start: fallbackStart, end: fallbackStart + 0.1))
            }
        }
        let avgConf: Double? = confCount > 0 ? (confSum / Double(confCount)) : nil
        return (words, avgConf)
    }

    private func emitLive(_ attributed: AttributedString, from engine: LiveResultFilter.Engine, start: Double, end: Double,
                          onEvent: @Sendable (LiveTranscriptionEvent) -> Void) {
        let text = Self.cleanLiveText(String(attributed.characters))
        let start = start.isFinite ? max(0, start) : 0
        let end = end.isFinite ? max(end, start + 0.25) : start + 0.5
        let event: LiveTranscriptionEvent? = stateLock.withLock {
            guard liveResults.accept(text, from: engine, start: start, end: end) else { return nil }
            return LiveTranscriptionEvent(text: text, startTime: max(start, liveResults.finalizedThrough),
                                          endTime: end, isFinal: false, confidence: nil,
                                          utterance: liveResults.utterance)
        }
        if var event {
            if usesParakeet { event.words = Self.extractTimedWords(from: attributed, fallbackStart: start).words }
            onEvent(event)
        }
    }

    private static func cleanLiveText(_ text: String) -> String {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep the live bubble readable if someone talks for a long stretch without a pause
        if cleaned.count > 320 {
            let suffix = String(cleaned.suffix(300))
            if let spaceIdx = suffix.firstIndex(of: " ") {
                return "…" + String(suffix[spaceIdx...]).trimmingCharacters(in: .whitespaces)
            }
            return "…" + suffix
        }
        return cleaned
    }

    // MARK: - Helpers

    private func resetStateForStart() {
        stateLock.lock()
        isStopped = false
        clock = []
        needsOrigin = true
        receivedFrames = 0
        appleFinalizedThrough = 0
        appleEnded = false
        pendingSamples.removeAll(keepingCapacity: true)
        liveResults = LiveResultFilter()
        stateLock.unlock()
    }

    private func beginStop() -> (Bool, [Float], AVAudioFormat?, AsyncStream<AnalyzerInput>.Continuation?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        if isStopped {
            return (true, [], nil, nil)
        }
        isStopped = true
        let rem = pendingSamples
        pendingSamples.removeAll(keepingCapacity: false)
        let fmt = analyzerFormat
        let cont = inputContinuation
        inputContinuation = nil
        return (false, rem, fmt, cont)
    }

    static func makeAnalyzerBuffer(from16kFloat samples: [Float], targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        let count = samples.count
        guard count > 0,
              let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(count)) else {
            return nil
        }
        outBuf.frameLength = AVAudioFrameCount(count)

        switch targetFormat.commonFormat {
        case .pcmFormatInt16:
            if targetFormat.isInterleaved {
                guard let dst = outBuf.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) else {
                    return nil
                }
                for i in 0..<count {
                    let clamped = max(-1.0, min(1.0, samples[i]))
                    dst[i] = Int16(clamped * 32767.0)
                }
            } else if let dst = outBuf.int16ChannelData?[0] {
                for i in 0..<count {
                    let clamped = max(-1.0, min(1.0, samples[i]))
                    dst[i] = Int16(clamped * 32767.0)
                }
            } else {
                return nil
            }
            return outBuf

        case .pcmFormatFloat32:
            guard let dst = outBuf.floatChannelData?[0] else { return nil }
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: count)
            }
            return outBuf

        default:
            return nil
        }
    }
}
