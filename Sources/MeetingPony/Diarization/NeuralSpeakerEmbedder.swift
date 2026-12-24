import FluidAudio
import Foundation

/// On-device neural speaker embeddings (pyannote segmentation + WeSpeaker ResNet, CoreML via FluidAudio).
/// Models (~30 MB) are downloaded once from Hugging Face and cached; until they are loaded,
/// `VoiceDiarizer` falls back to its MFCC voiceprints.
final class NeuralSpeakerEmbedder: @unchecked Sendable {
    static let shared = NeuralSpeakerEmbedder()

    private let lock = NSLock()
    private var manager: DiarizerManager?
    private var testReady = false
    private var loadTask: Task<Bool, Never>?
    private var loadInFlight = false
    private let testLoader: (@Sendable () async -> Bool)?
    /// Serializes CoreML inference (DiarizerManager is not thread-safe).
    private let inferenceLock = NSLock()

    init(testLoader: (@Sendable () async -> Bool)? = nil) {
        self.testLoader = testLoader
    }

    var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return manager != nil || testReady
    }

    /// Starts loading (downloading on first run) in the background. Safe to call repeatedly.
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
        let task = Task.detached(priority: .utility) { [weak self] () -> Bool in
            do {
                let models = try await DiarizerModels.downloadIfNeeded()
                let mgr = DiarizerManager()
                mgr.initialize(models: models)
                self?.lock.lock()
                self?.manager = mgr
                self?.loadInFlight = false
                self?.lock.unlock()
                return true
            } catch {
                NSLog("MeetingPony: neural speaker model unavailable (\(error)); using MFCC voiceprints")
                self?.lock.lock()
                self?.loadTask = nil // allow retry later (e.g. when network comes back)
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
                (manager != nil || testReady, loadInFlight)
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

    /// L2-normalized 256-d embedding for 16 kHz mono audio of (ideally) one speaker.
    /// Audio longer than 10 s is embedded in 10 s windows and averaged.
    func embed(_ audio: [Float]) -> [Float]? {
        lock.lock()
        let mgr = manager
        lock.unlock()
        guard let mgr, audio.count >= 8_000 else { return nil }

        let window = 160_000
        var windows: [ArraySlice<Float>] = []
        if audio.count <= window {
            windows = [audio[...]]
        } else {
            var start = 0
            while start < audio.count {
                let end = min(audio.count, start + window)
                if end - start >= 16_000 { windows.append(audio[start..<end]) }
                start += window
            }
        }

        inferenceLock.lock()
        defer { inferenceLock.unlock() }
        var sum = [Float](repeating: 0, count: 256)
        var count = 0
        for w in windows {
            guard let e = try? mgr.extractSpeakerEmbedding(from: Array(w)), e.count == sum.count else { continue }
            if e.allSatisfy({ $0 == 0 }) { continue }
            for i in 0..<e.count { sum[i] += e[i] }
            count += 1
        }
        guard count > 0 else { return nil }
        let norm = sqrt(sum.reduce(0) { $0 + $1 * $1 })
        guard norm > 1e-6 else { return nil }
        return sum.map { $0 / norm }
    }
}
