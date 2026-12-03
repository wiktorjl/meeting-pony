@preconcurrency import AVFoundation
import Foundation

/// Captures local microphone audio via AVAudioEngine, resamples cleanly via StreamingAudioResampler
/// (no AVAudioConverter stalls), and auto-recovers on AVAudioEngineConfigurationChange events
/// (e.g. when Core Audio aggregate taps or Bluetooth devices reconfigure).
final class MicrophoneCapture: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let resampler = StreamingAudioResampler()
    private let lock = NSLock()
    private var isRunning = false
    /// True once the engine's input node exists. Merely reading `engine.inputNode` creates the
    /// input unit through a synchronous system call that can block for over a second, so a
    /// capture that never started must not touch it when stopping.
    private var inputNodeCreated = false
    private var configObserver: NSObjectProtocol?
    private var activeCallback: (@Sendable (AVAudioPCMBuffer, Float) -> Void)?

    deinit {
        stop()
    }

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void) throws {
        stop()

        lock.lock()
        activeCallback = onBuffer
        isRunning = true
        resampler.reset()
        lock.unlock()

        try startEngineInternal()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    func stop() {
        lock.lock()
        isRunning = false
        activeCallback = nil
        let obs = configObserver
        configObserver = nil
        let hasInputNode = inputNodeCreated
        lock.unlock()

        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        guard hasInputNode else { return }

        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
    }

    private func startEngineInternal() throws {
        lock.lock(); inputNodeCreated = true; lock.unlock()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "MicrophoneCapture",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input device found."]
            )
        }

        inputNode.removeTap(onBus: 0)
        // Low-latency ~21 ms buffer size (1024 @ 48 kHz) and nil format to always match active HW format
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock()
            let running = self.isRunning
            let callback = self.activeCallback
            self.lock.unlock()

            guard running, let callback else { return }
            if let converted = self.resampler.convertTo16kMono(buffer) {
                callback(converted.buffer, converted.level)
            }
        }

        engine.prepare()
        try engine.start()
    }

    private func handleConfigurationChange() {
        lock.lock()
        let shouldRestart = isRunning && activeCallback != nil
        lock.unlock()
        guard shouldRestart else { return }

        // Auto-recover after Core Audio device/aggregate reconfiguration
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillRunning = self.isRunning
            self.lock.unlock()
            guard stillRunning else { return }

            self.engine.inputNode.removeTap(onBus: 0)
            if self.engine.isRunning {
                self.engine.stop()
            }
            self.engine.reset()
            self.resampler.reset()
            try? self.startEngineInternal()
        }
    }
}
