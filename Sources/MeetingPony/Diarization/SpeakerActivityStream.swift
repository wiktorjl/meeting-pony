import CryptoKit
import FluidAudio
import Foundation

/// The Nemotron 3 files Meeting Pony loads, pinned to one reviewed Hugging Face commit.
/// FluidAudio would otherwise follow the repository's moving `main` branch, so a new
/// install could receive different weights without an app update.
enum SpeakerActivityModelPin {
    static let repo = Repo.nemotron3Diarization
    static let revision = "25a90f97f254428d4b30374b76af9c74fdee8327"
    /// SHA-256 of every file the `.fast` preset reads, checked against the commit's object IDs.
    static let files: [String: String] = [
        "learnable_sil_emb.bin": "d4417b3c0eabdf7c47032fac2b5b5a7ee83d819a6ddda8fd8eaf74e2b5cc4ac7",
        "monolithic/v2/Nemotron3Diarizer_fast.mlmodelc/analytics/coremldata.bin":
            "f874278778095b9abfc07106fcbd0e877a8fd5dc34444c7a74331735b41eee68",
        "monolithic/v2/Nemotron3Diarizer_fast.mlmodelc/coremldata.bin":
            "cc3b262b0ac3028a749943bfe5b2502bd0e5d12c057b0d4d1fd2a2bbf9e4f1b2",
        "monolithic/v2/Nemotron3Diarizer_fast.mlmodelc/model.mil":
            "0ead6160e1152656f8c545b113c65d0ee3b73cb88dd96b8050039cdc58904ebf",
        "monolithic/v2/Nemotron3Diarizer_fast.mlmodelc/weights/weight.bin":
            "5efb213341eb1d772d662d852a9a9cf9f45372a599862e16035880742c491967",
    ]

    struct Mismatch: LocalizedError {
        let errorDescription: String?
    }

    /// Point FluidAudio's downloads of this repository at the pinned commit.
    static func apply() {
        ModelRegistry.revisionOverrides[repo.remotePath] = revision
    }

    /// FluidAudio's default cache folder for this repository.
    static var cacheDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
            .appendingPathComponent(repo.folderName, isDirectory: true)
    }

    /// Nil when every pinned file is present and unchanged, otherwise what is wrong.
    static func problem(in directory: URL = cacheDirectory) -> String? {
        for (path, expected) in files.sorted(by: { $0.key < $1.key }) {
            guard let actual = try? sha256(of: directory.appendingPathComponent(path)) else {
                return "\(path) is missing"
            }
            guard actual == expected else { return "\(path) doesn't match the pinned model" }
        }
        return nil
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Loads NVIDIA Nemotron 3 Diarization (CoreML, via FluidAudio) once and shares it.
/// Nemotron 3 is an end-to-end streaming diarizer (the successor to Streaming Sortformer): every
/// 10 ms it outputs the probability that each of up to 8 speakers is talking, ~1 s behind the audio.
/// Measured on real meeting audio (AMI): ~1 % of speech on the wrong speaker with 4 people, and
/// ~5 % with 8 people (Sortformer, limited to 4 speakers, put 25 % on the wrong person there).
final class SpeakerActivityModelStore: @unchecked Sendable {
    static let shared = SpeakerActivityModelStore()
    /// 1.04 s latency preset with a small FIFO, leaving Neural Engine headroom for speech recognition.
    static let config: Nemotron3Config = .fast

    private let lock = NSLock()
    private var models: Nemotron3Models?
    private var testReady = false
    private var loadTask: Task<Bool, Never>?
    private var loadInFlight = false
    private let testLoader: (@Sendable () async -> Bool)?
    /// CoreML predictions on the shared model are serialized across all streams.
    let inferenceLock = NSLock()

    init(testLoader: (@Sendable () async -> Bool)? = nil) {
        self.testLoader = testLoader
    }

    var loadedModels: Nemotron3Models? {
        lock.lock(); defer { lock.unlock() }
        return models
    }

    var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return models != nil || testReady
    }

    /// Starts loading (downloading ~190 MB on first run) in the background. Safe to call repeatedly.
    @discardableResult
    func loadIfNeeded() -> Task<Bool, Never> {
        lock.lock(); defer { lock.unlock() }
        if let loadTask { return loadTask }
        loadInFlight = true
        if let testLoader {
            let task = Task.detached(priority: .utility) { [weak self] () -> Bool in
                let ok = await testLoader()
                self?.lock.lock()
                self?.testReady = ok
                self?.loadInFlight = false
                if !ok { self?.loadTask = nil }
                self?.lock.unlock()
                return ok
            }
            loadTask = task
            return task
        }
        SpeakerActivityModelPin.apply()
        let task = Task.detached(priority: .utility) { [weak self] () -> Bool in
            do {
                let directory = SpeakerActivityModelPin.cacheDirectory
                let files = FileManager.default
                if files.fileExists(atPath: directory.path), let problem = SpeakerActivityModelPin.problem(in: directory) {
                    // Never load files that differ from the pinned commit; fetch that commit instead.
                    NSLog("MeetingPony: discarding cached speaker activity model (\(problem))")
                    try files.removeItem(at: directory)
                }
                let m = try await Nemotron3Models.loadFromHuggingFace(config: Self.config)
                if let problem = SpeakerActivityModelPin.problem(in: directory) {
                    try? files.removeItem(at: directory)
                    throw SpeakerActivityModelPin.Mismatch(errorDescription: problem)
                }
                self?.lock.lock()
                self?.models = m
                self?.loadInFlight = false
                self?.lock.unlock()
                return true
            } catch {
                NSLog("MeetingPony: Nemotron 3 diarizer unavailable (\(error)); falling back to voiceprint clustering")
                self?.lock.lock()
                self?.loadTask = nil // allow a retry later (e.g. when the network comes back)
                self?.loadInFlight = false
                self?.lock.unlock()
                return false
            }
        }
        loadTask = task
        return task
    }

    /// Waits up to `timeout` seconds for the model to become ready, returning promptly on
    /// readiness, load failure, timeout, or task cancellation (never blocking on an uncancellable
    /// download task inside a task group).
    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        if isReady { return true }
        guard !Task.isCancelled, timeout > 0 else { return isReady }
        _ = loadIfNeeded()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        let pollStep: Duration = .milliseconds(50)
        while !Task.isCancelled {
            let (ready, loading): (Bool, Bool) = lock.withLock {
                (models != nil || testReady, loadInFlight)
            }
            if ready { return true }
            if !loading { return false }
            let remaining = clock.now.duration(to: deadline)
            if remaining <= .zero { return isReady }
            do {
                try await clock.sleep(for: min(remaining, pollStep))
            } catch {
                return isReady
            }
        }
        return isReady
    }
}

struct SpeakerActivityChunk: Sendable {
    let probabilities: [Float]
    let frameCount: Int
    let numSpeakers: Int
}

protocol SpeakerActivityEngine: AnyObject {
    var streamedFrameCount: Int { get }
    func reset()
    func appendAudio(_ samples: [Float])
    func processBufferedAudio() throws -> [SpeakerActivityChunk]
    func finishStream() throws -> [SpeakerActivityChunk]
}

private final class Nemotron3ActivityEngine: SpeakerActivityEngine {
    private let diarizer: Nemotron3Diarizer

    init(models: Nemotron3Models) {
        self.diarizer = Nemotron3Diarizer(config: SpeakerActivityModelStore.config, models: models)
    }

    var streamedFrameCount: Int { diarizer.streamedFrameCount }
    func reset() { diarizer.reset() }
    func appendAudio(_ samples: [Float]) { diarizer.appendAudio(samples) }

    func processBufferedAudio() throws -> [SpeakerActivityChunk] {
        try diarizer.processBufferedAudio().map {
            SpeakerActivityChunk(probabilities: $0.probabilities, frameCount: $0.frameCount, numSpeakers: $0.numSpeakers)
        }
    }

    func finishStream() throws -> [SpeakerActivityChunk] {
        try diarizer.finishStream().map {
            SpeakerActivityChunk(probabilities: $0.probabilities, frameCount: $0.frameCount, numSpeakers: $0.numSpeakers)
        }
    }
}

/// One live audio channel running through Nemotron 3 on its own serial queue.
/// Keeps the per-frame speaker probabilities so transcript words can be attributed by time.
final class SpeakerActivityStream: @unchecked Sendable {
    static let slotCount = 8
    static let samplesPerFrame = 160 // 10 ms at 16 kHz
    static let defaultChunkFrames = SpeakerActivityModelStore.config.chunkLen * SpeakerActivityModelStore.config.subsamplingFactor
    static let defaultPausePadFrames =
        (SpeakerActivityModelStore.config.chunkLen + SpeakerActivityModelStore.config.chunkRightContext)
        * SpeakerActivityModelStore.config.subsamplingFactor + 8
    let frameSeconds = 0.01

    private let engine: any SpeakerActivityEngine
    private let chunkFrames: Int
    private let pausePadFrames: Int
    private let queue = DispatchQueue(label: "com.meetingpony.speaker-activity", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [Float] = []
    private var finished = false
    private var paused = false

    // Confined to `queue`:
    private var totalRealSamples = 0
    private var totalEngineSamples = 0
    private var engineOutputCursor = 0
    private var discardRanges: [(start: Int, end: Int)] = []

    // Probabilities [frames * slotCount] for frames baseFrame ..< baseFrame + probs.count / slotCount
    private var probs: [Float] = []
    private var baseFrame = 0
    private let keepFrames = 100 * 60 * 15 // 15 minutes of history

    convenience init(models: Nemotron3Models) {
        self.init(engine: Nemotron3ActivityEngine(models: models))
    }

    init(engine: any SpeakerActivityEngine,
         chunkFrames: Int = SpeakerActivityStream.defaultChunkFrames,
         pausePadFrames: Int = SpeakerActivityStream.defaultPausePadFrames) {
        self.engine = engine
        self.chunkFrames = chunkFrames
        self.pausePadFrames = pausePadFrames
        engine.reset()
    }

    /// End (seconds) of audio with committed speaker predictions.
    var coveredSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(baseFrame + probs.count / Self.slotCount) * frameSeconds
    }

    /// 16 kHz mono samples; processed in ~160 ms batches off the caller's thread.
    func append(_ samples: UnsafeBufferPointer<Float>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        paused = false
        pending.append(contentsOf: samples)
        let ready = pending.count >= 2_560
        var batch: [Float] = []
        if ready { batch = pending; pending.removeAll(keepingCapacity: true) }
        lock.unlock()
        guard ready else { return }
        queue.async { self.run(batch, final: false) }
    }

    /// Flushes buffered real audio through the model's right-context window on pause using
    /// temporary silence padding whose output frames are discarded, so tail words get speaker
    /// predictions immediately without advancing the recording timeline when capture resumes.
    func flushForPause() {
        lock.lock()
        guard !finished, !paused else { lock.unlock(); return }
        paused = true
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()
        queue.async {
            guard !batch.isEmpty || self.totalRealSamples > 0 else { return }
            self.run(batch, final: false, padFrames: self.pausePadFrames)
        }
    }

    /// Pushes buffered audio through the model and flushes its tail, so the end of the recording
    /// gets predictions. Audio appended afterwards is ignored.
    func finishInput() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        paused = false
        let batch = pending
        pending.removeAll()
        lock.unlock()
        queue.async { self.run(batch, final: true) }
    }

    /// Runs on `queue` only (Nemotron3Diarizer is not thread-safe).
    private func run(_ batch: [Float], final: Bool, padFrames: Int = 0) {
        let lockRef = SpeakerActivityModelStore.shared.inferenceLock
        lockRef.lock()
        var emitted: [SpeakerActivityChunk] = []
        var zeroPadFrames = 0

        if !batch.isEmpty {
            engine.appendAudio(batch)
            totalRealSamples += batch.count
            totalEngineSamples += batch.count
        }

        if padFrames > 0 {
            let padStartFrame = totalEngineSamples / Self.samplesPerFrame
            let silence = [Float](repeating: 0, count: padFrames * Self.samplesPerFrame)
            engine.appendAudio(silence)
            totalEngineSamples += silence.count
            discardRanges.append((start: padStartFrame, end: padStartFrame + padFrames))
        }

        let beforeBuffered = engine.streamedFrameCount
        do {
            emitted += try engine.processBufferedAudio()
        } catch {
            NSLog("MeetingPony: speaker activity model error \(error)")
            // The streaming frontend has already consumed the failing chunk (plus any earlier
            // chunks in the same call whose results were lost when the throw unwound). Pad with
            // zero-activity rows so all subsequent frames stay aligned to the audio timeline.
            let succeededBeforeThrow = max(0, engine.streamedFrameCount - beforeBuffered)
            zeroPadFrames += succeededBeforeThrow + chunkFrames
        }

        if final {
            let beforeFinal = engine.streamedFrameCount
            do {
                emitted += try engine.finishStream()
            } catch {
                NSLog("MeetingPony: speaker activity model finish error \(error)")
                let emittedFrames = emitted.reduce(0) { $0 + ($1.numSpeakers == Self.slotCount ? $1.frameCount : 0) }
                let expectedTotal = totalEngineSamples / Self.samplesPerFrame
                let accounted = engineOutputCursor + emittedFrames + zeroPadFrames
                let succeededBeforeThrow = max(0, engine.streamedFrameCount - beforeFinal)
                zeroPadFrames += max(0, max(succeededBeforeThrow, expectedTotal - accounted))
            }
        }
        lockRef.unlock()

        commitEngineOutput(chunks: emitted, zeroPadFrames: zeroPadFrames)
    }

    private func commitEngineOutput(chunks: [SpeakerActivityChunk], zeroPadFrames: Int) {
        var filtered: [Float] = []
        var addedFrames = 0

        func isSyntheticPadFrame(_ engineFrame: Int) -> Bool {
            while let first = discardRanges.first, engineFrame >= first.end {
                discardRanges.removeFirst()
            }
            if let first = discardRanges.first, engineFrame >= first.start && engineFrame < first.end {
                return true
            }
            return false
        }

        for chunk in chunks where chunk.numSpeakers == Self.slotCount {
            let count = min(chunk.frameCount, chunk.probabilities.count / Self.slotCount)
            for f in 0..<count {
                let engineFrame = engineOutputCursor
                engineOutputCursor += 1
                if !isSyntheticPadFrame(engineFrame) {
                    let offset = f * Self.slotCount
                    filtered.append(contentsOf: chunk.probabilities[offset..<(offset + Self.slotCount)])
                    addedFrames += 1
                }
            }
        }

        if zeroPadFrames > 0 {
            for _ in 0..<zeroPadFrames {
                let engineFrame = engineOutputCursor
                engineOutputCursor += 1
                if !isSyntheticPadFrame(engineFrame) {
                    filtered.append(contentsOf: repeatElement(Float(0), count: Self.slotCount))
                    addedFrames += 1
                }
            }
        }

        guard addedFrames > 0 else { return }

        lock.lock()
        probs.append(contentsOf: filtered)
        let frames = probs.count / Self.slotCount
        if frames > keepFrames + 100 * 60 { // trim in one-minute steps
            let drop = frames - keepFrames
            probs.removeFirst(drop * Self.slotCount)
            baseFrame += drop
        }
        lock.unlock()
    }

    /// Seconds of speech per speaker slot within [start, end) (sum of probability × frame length).
    func slotMass(from start: Double, to end: Double) -> [Float] {
        var mass = [Float](repeating: 0, count: Self.slotCount)
        lock.lock()
        defer { lock.unlock() }
        guard let frames = Self.retainedFrames(from: start, to: end, frameSeconds: frameSeconds,
                                               baseFrame: baseFrame, available: probs.count / Self.slotCount)
        else { return mass }
        let fs = Float(frameSeconds)
        probs.withUnsafeBufferPointer { p in
            for f in frames {
                let row = f * Self.slotCount
                for k in 0..<Self.slotCount { mass[k] += p[row + k] * fs }
            }
        }
        return mass
    }

    /// Indexes into the retained history for [start, end): at least one frame for a very short word,
    /// and nil when the range is outside the history. (A range that ended before the history used to
    /// read its first frame, which belongs to a different time and possibly a different speaker.)
    static func retainedFrames(from start: Double, to end: Double, frameSeconds: Double,
                               baseFrame: Int, available: Int) -> Range<Int>? {
        let first = Int((start / frameSeconds).rounded(.down)) - baseFrame
        let last = max(first + 1, Int((end / frameSeconds).rounded(.up)) - baseFrame)
        let lower = max(0, first), upper = min(available, last)
        return lower < upper ? lower..<upper : nil
    }

    /// WeSpeaker assumes that its input contains only one voice. Keep 10 ms frames
    /// with a confident target and no competing voice, skipping uncovered audio.
    func isolatedSpeech(in audio: [Float], startSample: Int, slot: Int) -> [Float] {
        let samplesPerFrame = Self.samplesPerFrame
        var result: [Float] = []
        result.reserveCapacity(audio.count)
        lock.lock()
        defer { lock.unlock() }
        let startFrame = (startSample + samplesPerFrame - 1) / samplesPerFrame
        let endFrame = min((startSample + audio.count) / samplesPerFrame, baseFrame + probs.count / Self.slotCount)
        guard endFrame > max(startFrame, baseFrame) else { return [] }
        for frame in max(startFrame, baseFrame)..<endFrame {
            let row = (frame - baseFrame) * Self.slotCount
            guard probs[row + slot] >= 0.65,
                  !(0..<Self.slotCount).contains(where: { $0 != slot && probs[row + $0] > 0.25 }) else { continue }
            let offset = frame * samplesPerFrame - startSample
            result.append(contentsOf: audio[offset..<(offset + samplesPerFrame)])
        }
        return result
    }

    /// Blocks (polling) until predictions cover `time`, the stream is flushed (for pause or stop),
    /// or `timeout` elapses.
    func waitForCoverage(through time: Double, timeout: TimeInterval) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while coveredSeconds < time, ProcessInfo.processInfo.systemUptime < deadline {
            lock.lock()
            let settled = finished || paused
            lock.unlock()
            if settled { queue.sync {}; return }
            Thread.sleep(forTimeInterval: 0.04)
        }
    }
}
