import AVFoundation
import CoreAudio
import Foundation

enum CoreAudioTapError: LocalizedError {
    case failedToCreateTap(OSStatus)
    case failedToCreateAggregateDevice(OSStatus)
    case failedToReadTapFormat(OSStatus)
    case failedToCreateIOProc(OSStatus)
    case failedToStartDevice(OSStatus)

    var errorDescription: String? {
        switch self {
        case .failedToCreateTap(let status):
            return "Could not create system audio tap (OSStatus \(status)). Make sure System Audio Recording permission is granted in System Settings → Privacy & Security → Screen & System Audio Recording."
        case .failedToCreateAggregateDevice(let status):
            return "Could not create aggregate capture device (OSStatus \(status))."
        case .failedToReadTapFormat(let status):
            return "Could not read audio tap stream format (OSStatus \(status))."
        case .failedToCreateIOProc(let status):
            return "Could not register audio IO callback (OSStatus \(status))."
        case .failedToStartDevice(let status):
            return "Could not start audio tap device (OSStatus \(status))."
        }
    }
}

protocol AudioInputCapturing: AnyObject {
    /// Starts capturing audio. Audio and events arrive on a background queue.
    func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws
    /// Stops capturing. Audio already captured is delivered before this returns.
    func stop()
    /// Starts capturing off the caller's thread so Core Audio setup does not block the main thread.
    func startAsync(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                    onEvent: @escaping @Sendable (CaptureEvent) -> Void) async throws
    /// Stops capturing off the caller's thread so Core Audio teardown does not block the main thread.
    func stopAsync() async
}

extension AudioInputCapturing {
    func startAsync(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                    onEvent: @escaping @Sendable (CaptureEvent) -> Void) async throws {
        try start(onAudio: onAudio, onEvent: onEvent)
    }

    func stopAsync() async {
        stop()
    }
}

protocol SystemAudioTapping: AudioInputCapturing {}

/// Captures the system mix except Meeting Pony itself with a private Core Audio tap.
///
/// The tap feeds a private aggregate device whose IOProc only copies samples into a ring; a drain
/// queue converts and delivers them. If no audio arrives for a while (the tap's device went away,
/// or coreaudiod restarted), the tap is recreated until audio flows again.
final class CoreAudioProcessTap: SystemAudioTapping, @unchecked Sendable {
    /// Progressive backoff delays (seconds) between stall-triggered tap recreations.
    static let recoveryBackoffDelays: [TimeInterval] = [5, 10, 20]

    private let ring = CaptureRing()
    private let drain: CaptureDrain
    /// Setup, teardown and recovery all happen here, one at a time.
    private let control = DispatchQueue(label: "com.meetingpony.calltap", qos: .userInitiated)

    // Confined to `control`:
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var input: HALInputProc?
    private var session = 0
    private var onEvent: (@Sendable (CaptureEvent) -> Void)?
    private var isStalled = false
    private var recoveryWork: DispatchWorkItem?
    private var recoveryAttempt = 0
    private var serviceRestart: PropertyListener?

    init() {
        drain = CaptureDrain(ring: ring, label: "com.meetingpony.calltap.drain")
    }

    deinit { stop() }

    func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        stop()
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

    // MARK: - Tap and device (control queue)

    private func startOnControlQueue(onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        self.onEvent = onEvent
        self.isStalled = false
        self.recoveryAttempt = 0
        serviceRestart = PropertyListener(object: AudioDevices.system, selector: kAudioHardwarePropertyServiceRestarted,
                                          queue: control) { [weak self] in
            self?.cancelRecovery()
            self?.recover()
        }
        try createTap()
    }

    private func stopOnControlQueue() {
        isStalled = false
        cancelRecovery()
        serviceRestart?.cancel()
        serviceRestart = nil
        teardownTap()
        onEvent = nil
    }

    private func createTap() throws {
        let me = Self.processObjectID(forPID: ProcessInfo.processInfo.processIdentifier)
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: me.map { [$0] } ?? [])
        description.name = "Meeting Pony Audio Tap"
        description.muteBehavior = .unmuted
        description.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &tap)
        guard tapStatus == noErr, tap != kAudioObjectUnknown else { throw CoreAudioTapError.failedToCreateTap(tapStatus) }
        tapID = tap

        var streamDescription = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
        let formatStatus = AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &size, &streamDescription)
        guard formatStatus == noErr, let format = InputFormat(streamDescription) else {
            teardownTap()
            throw CoreAudioTapError.failedToReadTapFormat(formatStatus)
        }

        var aggregate = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(Self.aggregateDescription(tapUID: description.uuid.uuidString) as CFDictionary,
                                                                 &aggregate)
        guard aggregateStatus == noErr, aggregate != kAudioObjectUnknown else {
            teardownTap()
            throw CoreAudioTapError.failedToCreateAggregateDevice(aggregateStatus)
        }
        aggregateID = aggregate

        session += 1
        do {
            let proc = try HALInputProc(device: aggregate, format: format, ring: ring, session: session)
            try proc.start()
            input = proc
        } catch HALInputError.failedToCreateIOProc(let status) {
            teardownTap()
            throw CoreAudioTapError.failedToCreateIOProc(status)
        } catch HALInputError.failedToStart(let status) {
            teardownTap()
            throw CoreAudioTapError.failedToStartDevice(status)
        }
    }

    private func teardownTap() {
        input?.stop()
        input = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Recovery

    /// Called on the drain's queue when audio stops or starts arriving again.
    private func stallChanged(_ stalled: Bool) {
        control.async { [weak self] in
            guard let self, self.onEvent != nil else { return }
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
        guard onEvent != nil, isStalled, recoveryWork == nil else { return }
        let delay = Self.recoveryBackoffDelays[min(recoveryAttempt, Self.recoveryBackoffDelays.count - 1)]
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.onEvent != nil, self.isStalled else { return }
            self.recoveryWork = nil
            self.recoveryAttempt += 1
            self.recover()
            if self.onEvent != nil && self.isStalled {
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

    /// Recreates the tap and its device: after coreaudiod restarts the old ones are gone.
    private func recover() {
        guard onEvent != nil else { return }
        PerfLog.shared.log("TAP_RECREATE")
        drain.disarmStallTimer()
        defer { drain.armStallTimer() }
        teardownTap()
        do {
            try createTap()
        } catch {
            PerfLog.shared.log("TAP_RECREATE_FAILED")
        }
    }

    /// The tap is the aggregate's only input and supplies its clock. Adding the
    /// default output device can also add a headset's microphone as input 0.
    ///
    /// The aggregate runs as soon as recording starts and reads silence until the tapped apps
    /// play. With tap auto-start it would instead wait for their first audio, and while it
    /// waits Core Audio can hold up a call app trying to open its microphone.
    static func aggregateDescription(tapUID: String) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey as String: "Meeting Pony Tap Device",
            kAudioAggregateDeviceUIDKey as String: "com.meetingpony.tap.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: false,
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapUIDKey as String: tapUID]
            ]
        ]
    }

    private static func processObjectID(forPID targetPID: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid = targetPID
        var objectID: AudioObjectID = kAudioObjectUnknown
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &outSize,
            &objectID
        )
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }
}
