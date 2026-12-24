import AVFoundation
import CoreAudio
import Foundation

protocol MicrophoneCapturing: AudioInputCapturing {
    /// Asks for microphone access if it hasn't been decided yet.
    func requestPermission() async -> Bool
}

enum MicrophoneCaptureError: LocalizedError {
    case noInputDevice
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Allow Meeting Pony to use your microphone in System Settings → Privacy & Security → Microphone, then start recording again."
        case .noInputDevice:
            return "No microphone is available. Connect one or choose an input in System Settings → Sound."
        }
    }
}

/// Captures the system's default input device.
///
/// An IOProc runs on the input device alone, so recording the microphone doesn't start the speakers
/// or depend on them (AVAudioEngine's input node paired the default input with the default output
/// in a private aggregate, and rebuilt itself whenever the output changed). The IOProc copies samples into a ring
/// and a drain queue delivers them. When the default input changes (a headset connects), the
/// capture moves to it; when the device's format changes, it restarts on the same device. The gap
/// becomes silence, so the microphone's timeline stays aligned with the call's.
final class MicrophoneCapture: MicrophoneCapturing, @unchecked Sendable {
    /// Progressive backoff delays (seconds) between stall-triggered recovery attempts, so slow-starting
    /// devices (e.g. Bluetooth HFP headsets) are not torn down every 2–3 seconds while coming up.
    static let recoveryBackoffDelays: [TimeInterval] = [5, 10, 20]

    private let ring = CaptureRing()
    private let drain: CaptureDrain
    /// Setup, teardown, device changes and recovery all happen here, one at a time.
    private let control = DispatchQueue(label: "com.meetingpony.mic", qos: .userInitiated)

    // Confined to `control`:
    private var isActive = false
    private var isStalled = false
    private var input: HALInputProc?
    private var session = 0
    private var onEvent: (@Sendable (CaptureEvent) -> Void)?
    private var defaultInputListener: PropertyListener?
    private var deviceListeners: [PropertyListener] = []
    private var pendingReattach: DispatchWorkItem?
    private var pendingReattachDeadline: TimeInterval?
    private var recoveryWork: DispatchWorkItem?
    private var recoveryAttempt = 0

    init() {
        drain = CaptureDrain(ring: ring, label: "com.meetingpony.mic.drain")
    }

    deinit { stop() }

    func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        stop()
        // Start drain with stall timer disarmed so slow AudioDeviceStart does not trigger a false stall.
        drain.start(onAudio: onAudio, onStall: { [weak self] stalled in self?.stallChanged(stalled) }, armStallTimer: false)
        do {
            try control.sync {
                try startOnControlQueue(onEvent: onEvent)
            }
            drain.armStallTimer()
        } catch {
            stop()
            throw error
        }
    }

    func startAsync(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                    onEvent: @escaping @Sendable (CaptureEvent) -> Void) async throws {
        await stopAsync()
        await drain.startAsync(onAudio: onAudio, onStall: { [weak self] stalled in self?.stallChanged(stalled) }, armStallTimer: false)
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                control.async {
                    do {
                        try self.startOnControlQueue(onEvent: onEvent)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            drain.armStallTimer()
        } catch {
            await stopAsync()
            throw error
        }
    }

    func stop() {
        control.sync {
            stopOnControlQueue()
        }
        drain.stop()
    }

    func stopAsync() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            control.async {
                self.stopOnControlQueue()
                continuation.resume()
            }
        }
        await drain.stopAsync()
    }

    // MARK: - Device (control queue)

    private func startOnControlQueue(onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        isActive = true
        isStalled = false
        recoveryAttempt = 0
        self.onEvent = onEvent
        // Register default-input listener BEFORE opening the device so changes during startup aren't missed.
        defaultInputListener = PropertyListener(object: AudioDevices.system, selector: kAudioHardwarePropertyDefaultInputDevice,
                                                queue: control) { [weak self] in self?.scheduleReattach(after: 0.5) }
        guard let device = AudioDevices.defaultInput() else { throw MicrophoneCaptureError.noInputDevice }
        try attach(device)
    }

    private func stopOnControlQueue() {
        isActive = false
        isStalled = false
        pendingReattach?.cancel()
        pendingReattach = nil
        pendingReattachDeadline = nil
        cancelRecovery()
        defaultInputListener?.cancel()
        defaultInputListener = nil
        detach()
        onEvent = nil
    }

    private func attach(_ device: AudioObjectID) throws {
        detach()
        guard let format = InputFormat.of(device: device) else { throw MicrophoneCaptureError.noInputDevice }
        // Register device listeners BEFORE AudioDeviceStart so format/death changes during startup aren't missed.
        // Until the new format is read, the running IOProc labels audio with the old rate, so
        // reattach quickly after a format change. A disappearing device gets a moment to settle.
        let formatChanged: () -> Void = { [weak self] in self?.scheduleReattach(after: 0.05) }
        let deviceChanged: () -> Void = { [weak self] in self?.scheduleReattach(after: 0.2) }
        deviceListeners = [
            PropertyListener(object: device, selector: kAudioDevicePropertyDeviceIsAlive, queue: control, handler: deviceChanged),
            PropertyListener(object: device, selector: kAudioDevicePropertyNominalSampleRate, queue: control, handler: formatChanged),
            PropertyListener(object: device, selector: kAudioDevicePropertyStreamConfiguration,
                             scope: kAudioObjectPropertyScopeInput, queue: control, handler: formatChanged),
        ].compactMap { $0 }

        session += 1
        do {
            let proc = try HALInputProc(device: device, format: format, ring: ring, session: session)
            try proc.start()
            input = proc
        } catch {
            detach()
            throw error
        }

        // Re-verify device liveness, format, and system default after AudioDeviceStart returns
        // in case any of them changed while the device was starting up.
        if !AudioDevices.isAlive(device) || InputFormat.of(device: device) != format || AudioDevices.defaultInput() != device {
            scheduleReattach(after: 0.05)
        }
    }

    private func detach() {
        deviceListeners.forEach { $0.cancel() }
        deviceListeners = []
        input?.stop()
        input = nil
    }

    private func scheduleReattach(after delay: TimeInterval) {
        guard isActive else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + delay
        // Never let a slower coalesce (e.g. 500 ms default-input change) push back an already-scheduled
        // urgent reattach (e.g. 50 ms format change).
        if pendingReattach != nil, let existingDeadline = pendingReattachDeadline, existingDeadline <= deadline {
            return
        }
        pendingReattach?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reattach(force: false) }
        pendingReattach = work
        pendingReattachDeadline = deadline
        control.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Captures the current default input: moves to it if it changed, or restarts on the same
    /// device if its format changed (or `force`, when audio stopped arriving).
    private func reattach(force: Bool) {
        guard isActive else { return }
        pendingReattach?.cancel()
        pendingReattach = nil
        pendingReattachDeadline = nil
        if !force {
            // Immediate reconfiguration from a property listener gets a fresh backoff window.
            cancelRecovery()
        }
        let previous = input?.device
        guard let device = AudioDevices.defaultInput() else {
            // Nothing to capture. The default-input listener brings the microphone back.
            detach()
            return
        }
        if !force, device == previous, let input, AudioDevices.isAlive(device), InputFormat.of(device: device) == input.format {
            return
        }
        drain.disarmStallTimer()
        defer { drain.armStallTimer() }
        do {
            try attach(device)
            if device != previous { onEvent?(.switchedDevice(AudioDevices.name(of: device))) }
        } catch {
            detach()
            PerfLog.shared.log("MIC_ATTACH_FAILED")
        }
    }

    /// Called on the drain's queue when audio stops or starts arriving again.
    private func stallChanged(_ stalled: Bool) {
        control.async { [weak self] in
            guard let self, self.isActive else { return }
            self.isStalled = stalled
            self.onEvent?(stalled ? .interrupted : .resumed)
            if stalled {
                self.scheduleRecovery()
            } else {
                self.cancelRecovery()
            }
        }
    }

    private func scheduleRecovery() {
        guard isActive, isStalled, recoveryWork == nil else { return }
        let delay = Self.recoveryBackoffDelays[min(recoveryAttempt, Self.recoveryBackoffDelays.count - 1)]
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.isStalled else { return }
            self.recoveryWork = nil
            self.recoveryAttempt += 1
            self.reattach(force: true)
            if self.isActive && self.isStalled {
                self.scheduleRecovery()
            }
        }
        recoveryWork = work
        control.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelRecovery() {
        recoveryWork?.cancel()
        recoveryWork = nil
        recoveryAttempt = 0
    }
}
