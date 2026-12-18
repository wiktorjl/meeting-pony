import AVFoundation
import CoreAudio
import Foundation

enum CoreAudioTapError: LocalizedError {
    case failedToCreateTap(OSStatus)
    case failedToCreateAggregateDevice(OSStatus)
    case failedToReadTapFormat(OSStatus)
    case failedToCreateIOProc(OSStatus)
    case failedToStartDevice(OSStatus)
    case unsupportedSource(String)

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
        case .unsupportedSource(let name):
            return "\(name) can't be captured as call audio."
        }
    }
}

protocol SystemAudioTapping: AnyObject {
    /// Starts capturing `source`. Audio and events arrive on a background queue.
    func start(source: AudioCaptureSource,
               onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws
    /// Stops capturing. Audio already captured is delivered before this returns.
    func stop()
}

/// Captures system audio or one app's call audio with a Core Audio process tap (no Screen
/// Recording permission or virtual audio driver).
///
/// The tap feeds a private aggregate device whose IOProc only copies samples into a ring; a drain
/// queue converts and delivers them. If no audio arrives for a while (the tap's device went away,
/// or coreaudiod restarted), the tap is recreated until audio flows again.
final class CoreAudioProcessTap: SystemAudioTapping, @unchecked Sendable {
    private let ring = CaptureRing()
    private let drain: CaptureDrain
    /// Setup, teardown, process refresh and recovery all happen here, one at a time.
    private let control = DispatchQueue(label: "com.meetingpony.calltap", qos: .userInitiated)

    // Confined to `control`:
    private var source: AudioCaptureSource?
    private var appBundlePaths: [String] = []
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var input: HALInputProc?
    private var attachedProcesses: Set<AudioObjectID> = []
    private var session = 0
    private var onEvent: (@Sendable (CaptureEvent) -> Void)?
    private var processRefresh: DispatchSourceTimer?
    private var recovery: DispatchSourceTimer?
    private var serviceRestart: PropertyListener?

    init() {
        drain = CaptureDrain(ring: ring, label: "com.meetingpony.calltap.drain")
    }

    deinit { stop() }

    func start(source: AudioCaptureSource,
               onAudio: @escaping @Sendable (CapturedAudio) -> Void,
               onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
        stop()
        guard source.isAllSystemAudio || source.bundleIdentifier != nil else {
            throw CoreAudioTapError.unsupportedSource(source.name)
        }
        drain.start(onAudio: onAudio, onStall: { [weak self] stalled in self?.stallChanged(stalled) })
        do {
            try control.sync {
                self.source = source
                self.onEvent = onEvent
                appBundlePaths = source.isAllSystemAudio ? [] : AudioSourceDiscovery.appBundlePaths(for: source)
                try createTap()
                if !source.isAllSystemAudio { followProcesses() }
                serviceRestart = PropertyListener(object: AudioDevices.system, selector: kAudioHardwarePropertyServiceRestarted,
                                                  queue: control) { [weak self] in self?.recover() }
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        control.sync {
            processRefresh?.cancel()
            processRefresh = nil
            recovery?.cancel()
            recovery = nil
            serviceRestart?.cancel()
            serviceRestart = nil
            teardownTap()
            source = nil
            onEvent = nil
        }
        drain.stop()
    }

    // MARK: - Tap and device (control queue)

    private func createTap() throws {
        guard let source else { return }
        let description: CATapDescription
        if source.isAllSystemAudio {
            let me = AudioSourceDiscovery.processObjectID(forPID: ProcessInfo.processInfo.processIdentifier)
            description = CATapDescription(monoGlobalTapButExcludeProcesses: me.map { [$0] } ?? [])
        } else {
            let processes = AudioSourceDiscovery.processObjects(for: source, appBundlePaths: appBundlePaths)
            description = CATapDescription(monoMixdownOfProcesses: processes)
            description.bundleIDs = source.tapBundleIDs
            description.isProcessRestoreEnabled = true
            attachedProcesses = Set(processes)
        }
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

    /// A process only gets an audio object once it first plays sound, so a helper that joins
    /// the call after recording starts (or a call that moves to a new Zoom helper) isn't in the
    /// tap yet. Process restoration only covers restarts. Update the tap without interrupting IO.
    private func followProcesses() {
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.refreshProcesses() }
        timer.resume()
        processRefresh = timer
    }

    private func refreshProcesses() {
        guard let source, tapID != kAudioObjectUnknown else { return }
        let current = Set(AudioSourceDiscovery.processObjects(for: source, appBundlePaths: appBundlePaths))
        guard current != attachedProcesses else { return }
        do {
            let tap = AudioHardwareTap(id: tapID)
            let description = try tap.description
            description.processes = Array(current)
            try tap.setDescription(description)
            attachedProcesses = current
        } catch {
            // Retry on the next pass if the process changed during the update.
            PerfLog.shared.log("TAP_PROCESS_REFRESH_FAILED")
        }
    }

    // MARK: - Recovery

    /// Called on the drain's queue when audio stops or starts arriving again.
    private func stallChanged(_ stalled: Bool) {
        control.async { [weak self] in
            guard let self, self.source != nil else { return }
            self.onEvent?(stalled ? .interrupted : .resumed)
            if stalled {
                self.retryUntilAudioReturns()
            } else {
                self.recovery?.cancel()
                self.recovery = nil
            }
        }
    }

    private func retryUntilAudioReturns() {
        guard recovery == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now(), repeating: 3)
        timer.setEventHandler { [weak self] in self?.recover() }
        timer.resume()
        recovery = timer
    }

    /// Recreates the tap and its device: after coreaudiod restarts the old ones are gone.
    private func recover() {
        guard source != nil else { return }
        PerfLog.shared.log("TAP_RECREATE")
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
    /// waits Core Audio holds up those apps' own device starts: Zoom, which opens its
    /// microphone before it plays anything, stayed on "Connecting…" until recording stopped.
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
}
