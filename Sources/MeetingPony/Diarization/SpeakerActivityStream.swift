import FluidAudio
import Foundation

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
    private var loadTask: Task<Bool, Never>?
    /// CoreML predictions on the shared model are serialized across all streams.
    let inferenceLock = NSLock()

    var loadedModels: Nemotron3Models? {
        lock.lock(); defer { lock.unlock() }
        return models
    }

    var isReady: Bool { loadedModels != nil }

    /// Starts loading (downloading ~190 MB on first run) in the background. Safe to call repeatedly.
    @discardableResult
    func loadIfNeeded() -> Task<Bool, Never> {
        lock.lock(); defer { lock.unlock() }
        if let loadTask { return loadTask }
        let task = Task.detached(priority: .utility) { [weak self] () -> Bool in
            do {
                let m = try await Nemotron3Models.loadFromHuggingFace(config: Self.config)
                self?.lock.lock()
                self?.models = m
                self?.lock.unlock()
                return true
            } catch {
                NSLog("MeetingPony: Nemotron 3 diarizer unavailable (\(error)); falling back to voiceprint clustering")
                self?.lock.lock()
                self?.loadTask = nil // allow a retry later (e.g. when the network comes back)
                self?.lock.unlock()
                return false
            }
        }
        loadTask = task
        return task
    }

    func waitUntilReady(timeout: TimeInterval) async -> Bool {
        if isReady { return true }
        let task = loadIfNeeded()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// One live audio channel running through Nemotron 3 on its own serial queue.
/// Keeps the per-frame speaker probabilities so transcript words can be attributed by time.
final class SpeakerActivityStream: @unchecked Sendable {
    static let slotCount = 8
    let frameSeconds = 0.01

    private let diarizer: Nemotron3Diarizer
    private let queue = DispatchQueue(label: "com.meetingpony.speaker-activity", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [Float] = []
    private var finished = false

    // Probabilities [frames * slotCount] for frames baseFrame ..< baseFrame + probs.count / slotCount
    private var probs: [Float] = []
    private var baseFrame = 0
    private let keepFrames = 100 * 60 * 15 // 15 minutes of history

    init(models: Nemotron3Models) {
        diarizer = Nemotron3Diarizer(config: SpeakerActivityModelStore.config, models: models)
        diarizer.reset()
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
        pending.append(contentsOf: samples)
        let ready = pending.count >= 2_560
        var batch: [Float] = []
        if ready { batch = pending; pending.removeAll(keepingCapacity: true) }
        lock.unlock()
        guard ready else { return }
        queue.async { self.run(batch, final: false) }
    }

    /// Pushes buffered audio through the model and flushes its tail, so the end of the recording
    /// gets predictions. Audio appended afterwards is ignored.
    func finishInput() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let batch = pending
        pending.removeAll()
        lock.unlock()
        queue.async { self.run(batch, final: true) }
    }

    /// Runs on `queue` only (Nemotron3Diarizer is not thread-safe).
    private func run(_ batch: [Float], final: Bool) {
        let lockRef = SpeakerActivityModelStore.shared.inferenceLock
        lockRef.lock()
        var chunks: [Nemotron3ChunkResult] = []
        do {
            if !batch.isEmpty { diarizer.appendAudio(batch) }
            chunks = try diarizer.processBufferedAudio()
            if final { chunks += try diarizer.finishStream() }
        } catch {
            NSLog("MeetingPony: speaker activity model error \(error)")
        }
        lockRef.unlock()
        guard !chunks.isEmpty else { return }

        lock.lock()
        for c in chunks where c.numSpeakers == Self.slotCount {
            probs.append(contentsOf: c.probabilities.prefix(c.frameCount * Self.slotCount))
        }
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
        let available = probs.count / Self.slotCount
        let f0 = max(0, Int((start / frameSeconds).rounded(.down)) - baseFrame)
        let f1 = min(available, max(f0 + 1, Int((end / frameSeconds).rounded(.up)) - baseFrame))
        guard f0 < f1 else { return mass }
        let fs = Float(frameSeconds)
        probs.withUnsafeBufferPointer { p in
            for f in f0..<f1 {
                let row = f * Self.slotCount
                for k in 0..<Self.slotCount { mass[k] += p[row + k] * fs }
            }
        }
        return mass
    }

    /// WeSpeaker assumes that its input contains only one voice. Keep 10 ms frames
    /// with a confident target and no competing voice, skipping uncovered audio.
    func isolatedSpeech(in audio: [Float], startSample: Int, slot: Int) -> [Float] {
        let samplesPerFrame = 160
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

    /// Blocks (polling) until predictions cover `time`, the stream is flushed, or `timeout` elapses.
    func waitForCoverage(through time: Double, timeout: TimeInterval) {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while coveredSeconds < time, ProcessInfo.processInfo.systemUptime < deadline {
            lock.lock(); let done = finished; lock.unlock()
            if done { queue.sync {}; return }
            Thread.sleep(forTimeInterval: 0.04)
        }
    }
}
