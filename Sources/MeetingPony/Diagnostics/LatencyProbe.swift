@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Headless real-time latency probe.
/// `MeetingPony --latency-probe <file.wav> [dictation|speech|app]`
/// Streams the file at 1x speed in 20 ms chunks (like a live tap) and logs when each
/// transcription update arrives relative to how much audio has been fed so far.
enum LatencyProbe {
    static func runAndExit(path: String, mode: String) -> Never {
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                try await run(path: path, mode: mode)
            } catch {
                fputs("PROBE ERROR: \(error)\n", stderr)
            }
            sem.signal()
        }
        sem.wait()
        exit(0)
    }

    private final class Log: @unchecked Sendable {
        let lock = NSLock()
        let t0 = ProcessInfo.processInfo.systemUptime
        var fedSeconds: Double = 0
        var lines: [String] = []
        var updateTimes: [Double] = []
        var lags: [Double] = []

        func now() -> Double { ProcessInfo.processInfo.systemUptime - t0 }

        func record(kind: String, text: String, audioEnd: Double) {
            lock.lock(); defer { lock.unlock() }
            let t = now()
            updateTimes.append(t)
            let lag = fedSeconds - audioEnd
            if kind != "FINAL" { lags.append(lag) }
            let words = text.split(separator: " ")
            let tail = words.suffix(7).joined(separator: " ")
            lines.append(String(format: "%6.2fs fed=%6.2f end=%6.2f lag=%5.2f %-5@ [%3d w] …%@",
                                t, fedSeconds, audioEnd, lag, kind as NSString, words.count, tail as NSString))
            print(lines.last!)
            fflush(stdout)
        }
    }

    static func run(path: String, mode: String) async throws {
        let url = URL(fileURLWithPath: path)
        let log = Log()
        print("=== Latency probe: \(url.lastPathComponent) mode=\(mode) ===")

        var feed: (@Sendable (AVAudioPCMBuffer) -> Void)!
        var finish: (@Sendable () async -> Void)!
        // Full-speed modes read ahead only as far as the app's imports do.
        var readAhead: ReadAheadLimit?

        let realtime = mode != "diarize"
        let diarizer = VoiceDiarizer()
        if mode == "diarize" && ProcessInfo.processInfo.environment["MEETINGPONY_NO_NEURAL"] != "1" {
            let t = ProcessInfo.processInfo.systemUptime
            let ok = await NeuralSpeakerEmbedder.shared.waitUntilReady(timeout: 300)
            let sf = ProcessInfo.processInfo.environment["MEETINGPONY_NO_ACTIVITY_MODEL"] == "1" ? false
                : await SpeakerActivityModelStore.shared.waitUntilReady(timeout: 300)
            print(String(format: "neural speaker model ready=%@ activity-model=%@ (%.1fs)", ok ? "yes" : "no", sf ? "yes" : "no", ProcessInfo.processInfo.systemUptime - t))
        }
        diarizer.reset()
        if mode == "app" || mode == "diarize" {
            let lt = LiveTranscriber()
            let quiet = mode == "diarize"
            if !realtime {
                readAhead = ReadAheadLimit { min(lt.finalizedThrough, diarizer.processedThrough) }
            }
            try await lt.start(liveDictation: realtime, onEvent: { ev in
                if ev.isFinal && quiet {
                    for p in diarizer.assignSpeakers(for: ev) {
                        print(String(format: "%6.2f-%6.2f %@: %@", p.startTime, p.endTime, p.speaker.label, p.text))
                    }
                } else if !quiet {
                    log.record(kind: ev.isFinal ? "FINAL" : "live", text: ev.text, audioEnd: ev.endTime)
                }
            }, onError: { e in print("error: \(e)") })
            feed = { diarizer.appendAudio($0); lt.appendBuffer($0) }
            finish = { diarizer.finishInput(); await lt.stopAndFinalize() }
        } else {
            let locale = Locale(identifier: "en_US")
            let module: any SpeechModule
            if mode == "dictation" {
                module = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                              reportingOptions: [.volatileResults, .frequentFinalization],
                                              attributeOptions: [.audioTimeRange])
            } else {
                module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                           reportingOptions: [.volatileResults, .fastResults],
                                           attributeOptions: [.audioTimeRange])
            }
            let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])!
            print("analyzer format: \(fmt)")
            let analyzer = SpeechAnalyzer(modules: [module])
            try await analyzer.prepareToAnalyze(in: fmt)
            let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
            let resultsTask = Task {
                if let d = module as? DictationTranscriber {
                    var dumped = false
                    for try await r in d.results {
                        if !dumped, log.fedSeconds > 9 {
                            dumped = true
                            for run in r.text.runs {
                                let tr = run.audioTimeRange
                                print(String(format: "   RUN %@ -> %@", String(r.text[run.range].characters).debugDescription,
                                             tr.map { String(format: "%.2f-%.2f", CMTimeGetSeconds($0.start), CMTimeGetSeconds(CMTimeRangeGetEnd($0))) } ?? "nil"))
                            }
                        }
                        let end = CMTimeGetSeconds(CMTimeRangeGetEnd(r.range))
                        log.record(kind: r.isFinal ? "FINAL" : "live", text: String(r.text.characters), audioEnd: end)
                    }
                } else if let s = module as? SpeechTranscriber {
                    for try await r in s.results {
                        let end = CMTimeGetSeconds(CMTimeRangeGetEnd(r.range))
                        log.record(kind: r.isFinal ? "FINAL" : "live", text: String(r.text.characters), audioEnd: end)
                    }
                }
            }
            try await analyzer.start(inputSequence: stream)
            let converter = Int16Converter(format: fmt)
            feed = { buf in if let b = converter.convert(buf) { cont.yield(AnalyzerInput(buffer: b)) } }
            finish = {
                cont.finish()
                try? await analyzer.finalizeAndFinishThroughEndOfInput()
                _ = try? await resultsTask.value
            }
        }

        // Real-time feed in 20 ms chunks
        let file = try AVAudioFile(forReading: url)
        let srcFmt = file.processingFormat
        let resampler = StreamingAudioResampler()
        let chunk = AVAudioFrameCount(srcFmt.sampleRate * 0.02)
        let start = ProcessInfo.processInfo.systemUptime
        var fed = 0.0
        while file.framePosition < file.length {
            if let limit = readAhead, !(await limit.waitUntilWithinLead(of: fed)) { readAhead = nil }
            guard let buf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: chunk) else { break }
            try file.read(into: buf, frameCount: chunk)
            if buf.frameLength == 0 { break }
            fed += Double(buf.frameLength) / srcFmt.sampleRate
            if let c = resampler.convertTo16kMono(buf) { feed(c.buffer) }
            log.lock.lock(); log.fedSeconds = fed; log.lock.unlock()
            let target = start + fed
            let wait = target - ProcessInfo.processInfo.systemUptime
            if realtime, wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
        }
        // 2 s of trailing silence, as in a live call
        if let silence = AVAudioPCMBuffer(pcmFormat: resampler.targetFormat, frameCapacity: 320) {
            silence.frameLength = 320
            memset(silence.floatChannelData![0], 0, 320 * 4)
            for _ in 0..<100 {
                feed(silence)
                fed += 0.02
                log.lock.lock(); log.fedSeconds = fed; log.lock.unlock()
                if realtime { try? await Task.sleep(nanoseconds: 20_000_000) }
            }
        }
        let tStop = ProcessInfo.processInfo.systemUptime
        await finish()
        print(String(format: "stop/finalize took %.2fs", ProcessInfo.processInfo.systemUptime - tStop))
        if !realtime {
            print("speakers: \(diarizer.allSpeakers().map { "\($0.label)=\($0.segmentCount)" })")
            return
        }

        log.lock.lock()
        let times = log.updateTimes
        let lags = log.lags.sorted()
        log.lock.unlock()
        var gaps: [Double] = []
        for i in 1..<max(1, times.count) { gaps.append(times[i] - times[i - 1]) }
        gaps.sort()
        func pct(_ a: [Double], _ p: Double) -> Double { a.isEmpty ? .nan : a[min(a.count - 1, Int(Double(a.count) * p))] }
        print(String(format: "\nupdates=%d  gap p50=%.2fs p90=%.2fs max=%.2fs   live-lag p50=%.2fs p90=%.2fs max=%.2fs",
                     times.count, pct(gaps, 0.5), pct(gaps, 0.9), gaps.last ?? .nan,
                     pct(lags, 0.5), pct(lags, 0.9), lags.last ?? .nan))
    }
}

/// 16 kHz Float32 mono -> analyzer format (Int16 or Float32), no resampling.
final class Int16Converter: @unchecked Sendable {
    let format: AVAudioFormat
    init(format: AVAudioFormat) { self.format = format }
    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let n = Int(input.frameLength)
        guard n > 0, let src = input.floatChannelData?[0],
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return nil }
        out.frameLength = AVAudioFrameCount(n)
        if format.commonFormat == .pcmFormatInt16, let dst = out.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) {
            for i in 0..<n { dst[i] = Int16(max(-1, min(1, src[i])) * 32767) }
        } else if format.commonFormat == .pcmFormatFloat32, let dst = out.floatChannelData?[0] {
            dst.update(from: src, count: n)
        } else { return nil }
        return out
    }
}
