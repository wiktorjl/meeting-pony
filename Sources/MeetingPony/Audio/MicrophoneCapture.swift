@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// Captures local microphone audio via AVAudioEngine (recreated fresh on each start/reconfiguration
/// to avoid stale AUHAL format `-10868` errors), with automatic fallback to AVCaptureSession if
/// AVAudioEngine still fails with `kAudioUnitErr_FormatNotSupported` (`-10868`).
final class MicrophoneCapture: NSObject, @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var captureSession: AVCaptureSession?
    private let captureQueue = DispatchQueue(label: "com.meetingpony.mic.capture", qos: .userInitiated)
    private let resampler = StreamingAudioResampler()
    private let lock = NSLock()
    // A pending device-change recovery must never restart the mic after Pause or Stop.
    private let lifecycleLock = NSRecursiveLock()
    private var isRunning = false
    private var configObserver: NSObjectProtocol?
    private var activeCallback: (@Sendable (AVAudioPCMBuffer, Float) -> Void)?

    private let pcm16kMonoFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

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
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stop()

        lock.lock()
        activeCallback = onBuffer
        isRunning = true
        resampler.reset()
        lock.unlock()

        // Try AVAudioEngine first (with fresh engine + short backoff retries for Core Audio
        // aggregate-tap / Bluetooth sample-rate settling). If AVAudioEngine still throws
        // format/HAL errors (e.g. -10868 kAudioUnitErr_FormatNotSupported), fall back cleanly
        // to AVCaptureSession + AVCaptureAudioDataOutput.
        var lastEngineError: Error?
        let delays: [TimeInterval] = [0.0, 0.15, 0.25]
        for (idx, delay) in delays.enumerated() {
            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
            }
            let useExplicitFormat = (idx == delays.count - 1)
            do {
                try startAudioEngine(useExplicitFormat: useExplicitFormat)
                return
            } catch {
                lastEngineError = error
                teardownAudioEngine()
                let nsErr = error as NSError
                // Retry on format/HAL reconfiguration errors; otherwise break to fallback.
                let isRetryableHAL = nsErr.domain == "com.apple.coreaudio.avfaudio"
                    || nsErr.domain == NSOSStatusErrorDomain
                if !isRetryableHAL { break }
            }
        }

        // Fallback: AVCaptureSession handles Bluetooth HFP, virtual mics, and aggregate devices
        // without AVAudioEngine's AUHAL `-10868` format constraint.
        do {
            try startCaptureSessionFallback()
            return
        } catch {
            stop()
            throw lastEngineError ?? error
        }
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.lock()
        isRunning = false
        activeCallback = nil
        let obs = configObserver
        configObserver = nil
        let session = captureSession
        captureSession = nil
        lock.unlock()

        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        teardownAudioEngine()
        if let session {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    // MARK: - AVAudioEngine Path

    private func teardownAudioEngine() {
        lock.lock()
        let currentEngine = engine
        engine = nil
        let obs = configObserver
        configObserver = nil
        lock.unlock()

        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        guard let currentEngine else { return }
        currentEngine.inputNode.removeTap(onBus: 0)
        if currentEngine.isRunning {
            currentEngine.stop()
        }
        currentEngine.reset()
    }

    private func startAudioEngine(useExplicitFormat: Bool) throws {
        teardownAudioEngine()

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let outFormat = inputNode.outputFormat(forBus: 0)
        let inFormat = inputNode.inputFormat(forBus: 0)

        let activeSampleRate = outFormat.sampleRate > 0 ? outFormat.sampleRate : inFormat.sampleRate
        let activeChannels = outFormat.channelCount > 0 ? outFormat.channelCount : inFormat.channelCount
        guard activeSampleRate > 0, activeChannels > 0 else {
            throw NSError(
                domain: "MicrophoneCapture",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input device found."]
            )
        }

        let tapFormat: AVAudioFormat?
        if useExplicitFormat {
            tapFormat = AVAudioFormat(
                standardFormatWithSampleRate: activeSampleRate,
                channels: activeChannels
            )
        } else {
            tapFormat = nil
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { [weak self] buffer, _ in
            self?.deliverAudioBuffer(buffer)
        }

        newEngine.prepare()
        try newEngine.start()

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }

        lock.lock()
        engine = newEngine
        configObserver = observer
        lock.unlock()
    }

    private func handleConfigurationChange() {
        lock.lock()
        let shouldRestart = isRunning && activeCallback != nil && captureSession == nil
        lock.unlock()
        guard shouldRestart else { return }

        // Auto-recover with a fresh AVAudioEngine after Core Audio device/aggregate reconfiguration
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.lifecycleLock.lock()
            defer { self.lifecycleLock.unlock() }
            self.lock.lock()
            let stillRunning = self.isRunning && self.captureSession == nil
            self.lock.unlock()
            guard stillRunning else { return }

            self.resampler.reset()
            do {
                try self.startAudioEngine(useExplicitFormat: false)
            } catch {
                self.teardownAudioEngine()
                do {
                    try self.startAudioEngine(useExplicitFormat: true)
                } catch {
                    self.teardownAudioEngine()
                    try? self.startCaptureSessionFallback()
                }
            }
        }
    }

    // MARK: - AVCaptureSession Fallback Path

    private func startCaptureSessionFallback() throws {
        guard let device = AVCaptureDevice.default(for: .audio) else {
            throw NSError(
                domain: "MicrophoneCapture",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input device found."]
            )
        }

        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)

        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw NSError(
                domain: "MicrophoneCapture",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Could not configure microphone capture session."]
            )
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()

        lock.lock()
        captureSession = session
        lock.unlock()

        session.startRunning()
    }

    private func deliverAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let running = isRunning
        let callback = activeCallback
        lock.unlock()

        guard running, let callback else { return }
        if let converted = resampler.convertTo16kMono(buffer) {
            callback(converted.buffer, converted.level)
        }
    }
}

extension MicrophoneCapture: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
              let pcmBuffer = AVAudioPCMBuffer(
                  pcmFormat: pcm16kMonoFormat,
                  frameCapacity: AVAudioFrameCount(frameCount)
              ),
              let channelData = pcmBuffer.floatChannelData?[0] else {
            return
        }

        let byteCount = frameCount * MemoryLayout<Float>.size
        guard CMBlockBufferGetDataLength(blockBuffer) >= byteCount else { return }
        let status = CMBlockBufferCopyDataBytes(
            blockBuffer,
            atOffset: 0,
            dataLength: byteCount,
            destination: channelData
        )
        guard status == kCMBlockBufferNoErr else { return }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        deliverAudioBuffer(pcmBuffer)
    }
}
