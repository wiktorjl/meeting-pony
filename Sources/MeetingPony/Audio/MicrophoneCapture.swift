import AVFoundation
import CoreAudio
import Foundation

protocol MicrophoneCapturing: AnyObject {
    /// Asks for microphone access if it hasn't been decided yet.
    func requestPermission() async -> Bool
    /// Starts capturing the microphone. Audio and events arrive on a background queue.
    func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws
    /// Stops capturing. Audio already captured is delivered before this returns.
    func stop()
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
    private let ring = CaptureRing()
    private let drain: CaptureDrain
    /// Setup, teardown, device changes and recovery all happen here, one at a time.
    private let control = DispatchQueue(label: "com.meetingpony.mic", qos: .userInitiated)

    // Confined to `control`:
    private var isActive = false
    private var input: HALInputProc?
    private var session = 0
    private var onEvent: (@Sendable (CaptureEvent) -> Void)?
    private var defaultInputListener: PropertyListener?
    private var deviceListeners: [PropertyListener] = []
    private var pendingReattach: DispatchWorkItem?
    private var recovery: DispatchSourceTimer?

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
        drain.start(onAudio: onAudio, onStall: { [weak self] stalled in self?.stallChanged(stalled) })
        do {
            try control.sync {
                isActive = true
                self.onEvent = onEvent
                guard let device = AudioDevices.defaultInput() else { throw MicrophoneCaptureError.noInputDevice }
                try attach(device)
                // Coalesce the bursts of changes while a Bluetooth headset connects.
                defaultInputListener = PropertyListener(object: AudioDevices.system, selector: kAudioHardwarePropertyDefaultInputDevice,
                                                        queue: control) { [weak self] in self?.scheduleReattach(after: 0.5) }
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        control.sync {
            isActive = false
            pendingReattach?.cancel()
            pendingReattach = nil
            recovery?.cancel()
            recovery = nil
            defaultInputListener?.cancel()
            defaultInputListener = nil
            detach()
            onEvent = nil
        }
        drain.stop()
    }

    // MARK: - Device (control queue)

    private func attach(_ device: AudioObjectID) throws {
        detach()
        guard let format = InputFormat.of(device: device) else { throw MicrophoneCaptureError.noInputDevice }
        session += 1
        let proc = try HALInputProc(device: device, format: format, ring: ring, session: session)
        try proc.start()
        input = proc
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
    }

    private func detach() {
        deviceListeners.forEach { $0.cancel() }
        deviceListeners = []
        input?.stop()
        input = nil
    }

    private func scheduleReattach(after delay: TimeInterval) {
        guard isActive else { return }
        pendingReattach?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reattach(force: false) }
        pendingReattach = work
        control.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Captures the current default input: moves to it if it changed, or restarts on the same
    /// device if its format changed (or `force`, when audio stopped arriving).
    private func reattach(force: Bool) {
        guard isActive else { return }
        pendingReattach = nil
        let previous = input?.device
        guard let device = AudioDevices.defaultInput() else {
            // Nothing to capture. The default-input listener brings the microphone back.
            detach()
            return
        }
        if !force, device == previous, let input, AudioDevices.isAlive(device), InputFormat.of(device: device) == input.format {
            return
        }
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
            self.onEvent?(stalled ? .interrupted : .resumed)
            if stalled {
                guard self.recovery == nil else { return }
                let timer = DispatchSource.makeTimerSource(queue: self.control)
                timer.schedule(deadline: .now(), repeating: 3)
                timer.setEventHandler { [weak self] in self?.reattach(force: true) }
                timer.resume()
                self.recovery = timer
            } else {
                self.recovery?.cancel()
                self.recovery = nil
            }
        }
    }
}
