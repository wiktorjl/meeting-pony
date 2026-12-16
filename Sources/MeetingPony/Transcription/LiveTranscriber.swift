@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

/// A recognized token (usually a word, with its leading space/punctuation) and its audio time range.
struct TimedWord: Sendable, Equatable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

struct LiveTranscriptionEvent: Sendable {
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let isFinal: Bool
    let confidence: Double?
    /// Word timings (finalized sentences only), used to split a sentence between speakers.
    var words: [TimedWord] = []
    var emittedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
}

/// Low-latency on-device transcriber built from two macOS 26 `SpeechAnalyzer`s fed the same audio:
/// - `DictationTranscriber` (own analyzer) streams live words every ~250 ms, ~0.1 s behind the speaker.
/// - `SpeechTranscriber` produces clean, punctuated, time-indexed finalized sentences (~1 s behind).
/// Uses direct 40 ms Float32 -> Int16 chunking (zero AVAudioConverter stalls).
final class LiveTranscriber: @unchecked Sendable {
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
    /// Host uptime corresponding to audio time 0 of this transcriber's stream.
    private var streamStartUptime: TimeInterval?
    private var receivedFrames: Int64 = 0

    // Tracks finalized watermark from SpeechTranscriber so live DictationTranscriber captions
    // only display the fresh, unfinalized words currently being spoken.
    private var finalizedEndTime: TimeInterval = 0
    private var lastEmittedLiveText: String = ""

    func start(
        localeIdentifier: String = "en_US",
        farField: Bool = false,
        onEvent: @escaping @Sendable (LiveTranscriptionEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        await stopAndFinalize()
        resetStateForStart()

        let requestedLocale = Locale(identifier: localeIdentifier)
        let resolvedSpeechLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale)
            ?? Locale(identifier: "en_US")
        let resolvedDictLocale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale)
            ?? resolvedSpeechLocale

        let sTranscriber = SpeechTranscriber(
            locale: resolvedSpeechLocale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )

        let dHints: Set<DictationTranscriber.ContentHint> = farField ? [.farField] : []
        let dTranscriber = DictationTranscriber(
            locale: resolvedDictLocale,
            contentHints: dHints,
            transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: [.audioTimeRange]
        )

        var activeModules: [any SpeechModule] = [sTranscriber]

        // Include DictationTranscriber whenever installed/available for ~250ms word-by-word streaming
        let dictStatus = await AssetInventory.status(forModules: [dTranscriber])
        let useDictationForLive = (dictStatus == .installed || dictStatus == .supported)
        if dictStatus == .supported {
            if let req = try? await AssetInventory.assetInstallationRequest(supporting: [dTranscriber]) {
                try? await req.downloadAndInstall()
            }
        }
        if useDictationForLive {
            activeModules.insert(dTranscriber, at: 0)
        }

        let speechStatus = await AssetInventory.status(forModules: [sTranscriber])
        if speechStatus == .supported {
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [sTranscriber]) {
                try await req.downloadAndInstall()
            }
        }

        let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: activeModules)
            ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        self.analyzerFormat = bestFormat

        let speechAnalyzer = SpeechAnalyzer(modules: [sTranscriber])
        try await speechAnalyzer.prepareToAnalyze(in: bestFormat)

        var dictAnalyzer: SpeechAnalyzer?
        var dictStream: AsyncStream<AnalyzerInput>?
        if useDictationForLive {
            let da = SpeechAnalyzer(modules: [dTranscriber])
            try await da.prepareToAnalyze(in: bestFormat)
            let (ds, dc) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
            dictAnalyzer = da
            dictStream = ds
            self.dictationAnalyzer = da
            self.dictationContinuation = dc
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        self.speechTranscriber = sTranscriber
        self.dictationTranscriber = useDictationForLive ? dTranscriber : nil
        self.analyzer = speechAnalyzer
        self.inputContinuation = continuation

        // Stream 1: ~250 ms word-by-word live captions from DictationTranscriber.
        // Dictation reports one time range for the whole utterance (no per-word timing), so instead of
        // slicing words we re-align it: whenever SpeechTranscriber commits a sentence ending at T, we call
        // `analyzer.finalize(through: T)` (see Stream 2). Dictation then restarts its volatile text after T,
        // and any stale result that still starts before T is dropped so committed words never repeat.
        if useDictationForLive {
            self.dictationResultsTask = Task { [weak self] in
                do {
                    for try await result in dTranscriber.results {
                        guard let self else { break }
                        let startSec = max(0, CMTimeGetSeconds(result.range.start))
                        let endSec = CMTimeGetSeconds(CMTimeRangeGetEnd(result.range))
                        if result.isFinal { continue }
                        guard self.isFreshDictationResult(startTime: startSec) else { continue }

                        let liveText = Self.cleanLiveText(String(result.text.characters))
                        guard !liveText.isEmpty, self.recordLiveTextIfChanged(liveText) else { continue }
                        onEvent(
                            LiveTranscriptionEvent(
                                text: liveText,
                                startTime: startSec.isFinite ? startSec : 0,
                                endTime: endSec.isFinite ? max(endSec, startSec + 0.25) : startSec + 0.5,
                                isFinal: false,
                                confidence: nil
                            )
                        )
                    }
                } catch {
                    // Non-fatal: SpeechTranscriber stream still runs as authoritative backup
                }
            }
        }

        // Stream 2: Clean, punctuated finalized turns (and fallback volatile results) from SpeechTranscriber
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
                        var confSum = 0.0
                        var confCount = 0
                        var words: [TimedWord] = []
                        for run in result.text.runs {
                            if let c = run.transcriptionConfidence {
                                confSum += c
                                confCount += 1
                            }
                            let piece = String(result.text[run.range].characters)
                            if let tr = run.audioTimeRange {
                                let ws = CMTimeGetSeconds(tr.start)
                                let we = CMTimeGetSeconds(CMTimeRangeGetEnd(tr))
                                if ws.isFinite, we.isFinite {
                                    words.append(TimedWord(text: piece, start: ws, end: max(we, ws + 0.02)))
                                    continue
                                }
                            }
                            // Untimed text (spaces/punctuation): attach to the previous word
                            if let last = words.popLast() {
                                words.append(TimedWord(text: last.text + piece, start: last.start, end: last.end))
                            } else if !piece.trimmingCharacters(in: .whitespaces).isEmpty {
                                words.append(TimedWord(text: piece, start: startSec, end: startSec + 0.1))
                            }
                        }
                        let avgConf: Double? = confCount > 0 ? (confSum / Double(confCount)) : nil

                        self.advanceFinalizedWatermark(endTime: endSec, text: rawText)
                        if useDictationForLive, endSec.isFinite {
                            // Re-align DictationTranscriber so its live text restarts after this sentence
                            let through = CMTime(seconds: endSec, preferredTimescale: 16_000)
                            if let dictAnalyzer {
                                Task { try? await dictAnalyzer.finalize(through: through) }
                            }
                        }
                        onEvent(
                            LiveTranscriptionEvent(
                                text: rawText,
                                startTime: startSec.isFinite ? startSec : 0,
                                endTime: endSec.isFinite ? endSec : 0.5,
                                isFinal: true,
                                confidence: avgConf,
                                words: words
                            )
                        )
                    } else if !useDictationForLive {
                        onEvent(
                            LiveTranscriptionEvent(
                                text: rawText,
                                startTime: startSec.isFinite ? startSec : 0,
                                endTime: endSec.isFinite ? endSec : 0.5,
                                isFinal: false,
                                confidence: nil
                            )
                        )
                    }
                }
            } catch {
                if !Task.isCancelled {
                    onError(error)
                }
            }
        }

        try await speechAnalyzer.start(inputSequence: stream)
        if let dictAnalyzer, let dictStream {
            try await dictAnalyzer.start(inputSequence: dictStream)
        }
    }

    /// Accepts 16 kHz Float32 mono buffers, batches into 40 ms chunks,
    /// and converts directly to SpeechAnalyzer's native 16 kHz Int16 format.
    func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let src = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        stateLock.lock()
        guard !isStopped, let continuation = inputContinuation, let targetFormat = analyzerFormat else {
            stateLock.unlock()
            return
        }
        let dictContinuation = dictationContinuation
        receivedFrames += Int64(count)
        if streamStartUptime == nil {
            streamStartUptime = ProcessInfo.processInfo.systemUptime - Double(receivedFrames) / 16_000
        }

        pendingSamples.append(contentsOf: UnsafeBufferPointer(start: src, count: count))

        var readyChunks: [[Float]] = []
        while pendingSamples.count >= chunkFrameCount {
            readyChunks.append(Array(pendingSamples.prefix(chunkFrameCount)))
            pendingSamples.removeFirst(chunkFrameCount)
        }
        stateLock.unlock()

        for chunk in readyChunks {
            if let pcm = makeAnalyzerBuffer(from16kFloat: chunk, targetFormat: targetFormat) {
                continuation.yield(AnalyzerInput(buffer: pcm))
            }
            if let dictContinuation, let pcm = makeAnalyzerBuffer(from16kFloat: chunk, targetFormat: targetFormat) {
                dictContinuation.yield(AnalyzerInput(buffer: pcm))
            }
        }
    }

    /// Finish the words already supplied to Speech without ending its input stream.
    func pause() {
        let frames = stateLock.withLock { receivedFrames - Int64(pendingSamples.count) }
        guard frames > 0, let analyzer else { return }
        let boundary = CMTime(value: frames, timescale: 16_000)
        Task { try? await analyzer.finalize(through: boundary) }
    }

    /// The first buffer after a pause establishes the new mapping for mic echo detection.
    func resume() {
        stateLock.withLock { streamStartUptime = nil }
    }

    /// Flushes remaining buffered samples and finalizes remaining speech cleanly.
    func stopAndFinalize() async {
        let (alreadyStopped, remaining, targetFormat, continuation) = beginStop()
        guard !alreadyStopped else { return }

        if !remaining.isEmpty, let targetFormat, let continuation,
           let pcm = makeAnalyzerBuffer(from16kFloat: remaining, targetFormat: targetFormat) {
            continuation.yield(AnalyzerInput(buffer: pcm))
        }

        continuation?.finish()
        stateLock.lock()
        let dictContinuation = dictationContinuation
        dictationContinuation = nil
        let dictAnalyzer = dictationAnalyzer
        dictationAnalyzer = nil
        stateLock.unlock()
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
        return streamStartUptime.map { $0 + t }
    }

    // MARK: - Live Text Alignment

    /// A dictation result is stale if it began before the last committed sentence ended.
    private func isFreshDictationResult(startTime: TimeInterval) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return startTime >= finalizedEndTime - 0.35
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

    private func advanceFinalizedWatermark(endTime: TimeInterval, text: String) {
        stateLock.lock()
        finalizedEndTime = max(finalizedEndTime, endTime)
        lastEmittedLiveText = ""
        stateLock.unlock()
    }

    private func recordLiveTextIfChanged(_ text: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if text == lastEmittedLiveText {
            return false
        }
        lastEmittedLiveText = text
        return true
    }

    // MARK: - Helpers

    private func resetStateForStart() {
        stateLock.lock()
        isStopped = false
        streamStartUptime = nil
        receivedFrames = 0
        pendingSamples.removeAll(keepingCapacity: true)
        finalizedEndTime = 0
        lastEmittedLiveText = ""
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

    private func makeAnalyzerBuffer(from16kFloat samples: [Float], targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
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
