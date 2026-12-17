import AVFoundation
import FluidAudio
import Foundation

/// `MeetingPony --diarize-eval <file.wav> <engine>` — runs a FluidAudio diarizer over a file and prints
/// `start end speaker` lines (seconds) for scoring against a reference RTTM.
/// Engines: lseend-dihard3, lseend-ami, lseend-callhome, sortformer, offline.
enum DiarizationEval {
    static func runAndExit(path: String, engine: String) -> Never {
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await run(path: path, engine: engine) } catch { fputs("EVAL ERROR: \(error)\n", stderr) }
            sem.signal()
        }
        sem.wait()
        exit(0)
    }

    static func loadMono16k(_ path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buf)
        let resampler = StreamingAudioResampler()
        guard let out = resampler.convertTo16kMono(buf) else { return [] }
        return Array(UnsafeBufferPointer(start: out.buffer.floatChannelData![0], count: Int(out.buffer.frameLength)))
    }

    static func run(path: String, engine: String) async throws {
        SpeakerActivityModelPin.apply()
        let audio = try loadMono16k(path)
        let t0 = Date()
        var lines: [(Float, Float, String)] = []
        switch engine {
        case _ where engine.hasPrefix("nemotron"):
            // nemotron-fast | nemotron-low | nemotron-fast32 | nemotron-fast128
            let name = engine.replacingOccurrences(of: "nemotron-", with: "")
            let cfg: Nemotron3Config = name == "low" ? .low : name == "fast32" ? .fast32 : name == "fast128" ? .fast128 : .fast
            let models = try await Nemotron3Models.loadFromHuggingFace(config: cfg)
            let d = Nemotron3Diarizer(config: cfg, models: models)
            d.reset()
            var probs: [Float] = []
            var i = 0
            while i < audio.count {
                let end = min(audio.count, i + 1600)
                d.appendAudio(Array(audio[i..<end]))
                for c in try d.processBufferedAudio() { probs += c.probabilities }
                i = end
            }
            for c in try d.finishStream() { probs += c.probabilities }
            let n = 8
            let argmax = ProcessInfo.processInfo.environment["EVAL_ARGMAX"] == "1"
            for f in 0..<(probs.count / n) {
                var best = 0; var bp: Float = -1
                for k in 0..<n where probs[f * n + k] > bp { bp = probs[f * n + k]; best = k }
                if argmax ? bp > 0.05 : bp > 0.5 { lines.append((Float(f) * 0.01, Float(f + 1) * 0.01, "S\(best)")) }
            }
        case "offline":
            let mgr = OfflineDiarizerManager()
            try await mgr.prepareModels()
            let res = try await mgr.process(audio: audio)
            lines = res.segments.map { ($0.startTimeSeconds, $0.endTimeSeconds, $0.speakerId) }
        default:
            let diarizer: any Diarizer
            if engine.hasPrefix("sortformer") {
                let cfg: SortformerConfig = engine.hasSuffix("balanced") ? .balancedV2_1 : engine.hasSuffix("v2") ? .fastV2 : .default
                let sf = SortformerDiarizer(config: cfg)
                let models = try await SortformerModels.loadFromHuggingFace(config: cfg)
                sf.initialize(models: models)
                diarizer = sf
            } else {
                let variant: LSEENDVariant = engine.hasSuffix("ami") ? .ami : engine.hasSuffix("callhome") ? .callhome : .dihard3
                diarizer = try await LSEENDDiarizer(variant: variant)
            }
            // Stream in 100 ms chunks, as live capture would
            var i = 0
            while i < audio.count {
                let end = min(audio.count, i + 1600)
                try diarizer.addAudio(audio[i..<end], sourceSampleRate: 16_000)
                _ = try diarizer.process()
                i = end
            }
            _ = try diarizer.finalizeSession()
            if ProcessInfo.processInfo.environment["EVAL_ARGMAX"] == "1" {
                // Attribution view: every frame with any activity goes to its most likely speaker
                let tl = diarizer.timeline
                let preds = tl.finalizedPredictions
                let n = tl.speakerCapacity
                let fd = tl.config.frameDurationSeconds
                for f in 0..<(preds.count / n) {
                    var best = 0; var bp: Float = -1
                    for k in 0..<n where preds[f * n + k] > bp { bp = preds[f * n + k]; best = k }
                    if bp > 0.05 { lines.append((Float(f) * fd, Float(f + 1) * fd, "S\(best)")) }
                }
            } else {
                for (idx, sp) in diarizer.timeline.speakers {
                    for s in sp.finalizedSegments { lines.append((s.startTime, s.endTime, "S\(idx)")) }
                }
            }
        }
        lines.sort { $0.0 < $1.0 }
        for l in lines { print(String(format: "SEG %.2f %.2f %@", l.0, l.1, l.2)) }
        print(String(format: "# %@ took %.1fs for %.0fs audio", engine, Date().timeIntervalSince(t0), Double(audio.count) / 16_000))
    }
}
