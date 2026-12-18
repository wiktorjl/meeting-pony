import AVFoundation
import CoreAudio
import Foundation

enum CoreAudioTapError: LocalizedError {
    case failedToCreateTap(OSStatus)
    case failedToCreateAggregateDevice(OSStatus)
    case failedToReadTapFormat(OSStatus)
    case failedToCreateIOProc(OSStatus)
    case failedToStartDevice(OSStatus)
    case processNotProducingAudio(String)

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
        case .processNotProducingAudio(let name):
            return "\(name) does not have an active audio stream yet. Try switching to 'All System Audio' or join the call first."
        }
    }
}

protocol SystemAudioTapping: AnyObject {
    func start(source: AudioCaptureSource, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void) throws
    func stop()
}

/// Captures system audio or a specific conference call app's audio using macOS Core Audio Process Taps (macOS 14.2+).
final class CoreAudioProcessTap: SystemAudioTapping {
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private let callbackQueue = DispatchQueue(label: "com.meetingpony.coreaudiotap", qos: .userInteractive)

    private var tapStreamFormat: AVAudioFormat?
    private let resampler = StreamingAudioResampler()

    private var isRunning = false
    private var processRefresh: Task<Void, Never>?

    init() {}

    deinit {
        stop()
    }

    func start(
        source: AudioCaptureSource,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void
    ) throws {
        stop()

        let myPID = ProcessInfo.processInfo.processIdentifier
        let myProcessObject = AudioSourceDiscovery.processObjectID(forPID: myPID)

        let tapDescription: CATapDescription
        var appBundlePaths: [String] = []
        if source.isAllSystemAudio {
            let excludeList: [AudioObjectID] = myProcessObject.map { [$0] } ?? []
            tapDescription = CATapDescription(monoGlobalTapButExcludeProcesses: excludeList)
        } else if source.bundleIdentifier != nil {
            appBundlePaths = AudioSourceDiscovery.appBundlePaths(for: source)
            let processes = AudioSourceDiscovery.processObjects(for: source, appBundlePaths: appBundlePaths)
            tapDescription = CATapDescription(monoMixdownOfProcesses: processes)
            tapDescription.bundleIDs = source.tapBundleIDs
            tapDescription.isProcessRestoreEnabled = true
        } else {
            throw CoreAudioTapError.processNotProducingAudio(source.name)
        }

        tapDescription.name = "Meeting Pony Audio Tap"
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            throw CoreAudioTapError.failedToCreateTap(tapStatus)
        }
        self.tapID = createdTapID

        // Read tap stream format
        var streamDesc = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTapID, &formatAddr, 0, nil, &formatSize, &streamDesc)
        guard fmtStatus == noErr else {
            stop()
            throw CoreAudioTapError.failedToReadTapFormat(fmtStatus)
        }

        guard let sourceFormat = AVAudioFormat(streamDescription: &streamDesc) else {
            stop()
            throw CoreAudioTapError.failedToReadTapFormat(-1)
        }
        self.tapStreamFormat = sourceFormat
        self.resampler.reset()

        let aggDict = Self.aggregateDescription(tapUID: tapDescription.uuid.uuidString)
        var createdAggID: AudioObjectID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &createdAggID)
        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            stop()
            throw CoreAudioTapError.failedToCreateAggregateDevice(aggStatus)
        }
        self.aggregateDeviceID = createdAggID

        var createdProcID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, createdAggID, callbackQueue) {
            [weak self] _, inInputData, _, _, _ in
            guard let self, self.isRunning else { return }
            self.handleInputBufferList(inInputData, onBuffer: onBuffer)
        }
        guard procStatus == noErr, let validProcID = createdProcID else {
            stop()
            throw CoreAudioTapError.failedToCreateIOProc(procStatus)
        }
        self.ioProcID = validProcID

        self.isRunning = true
        let startStatus = AudioDeviceStart(createdAggID, validProcID)
        guard startStatus == noErr else {
            self.isRunning = false
            stop()
            throw CoreAudioTapError.failedToStartDevice(startStatus)
        }
        if !source.isAllSystemAudio {
            followProcesses(of: source, appBundlePaths: appBundlePaths,
                            tap: AudioHardwareTap(id: createdTapID), initial: tapDescription.processes)
        }
    }

    /// A process only gets an audio object once it first plays sound, so a helper that joins
    /// the call after recording starts (or a call that moves to a new Zoom helper) isn't in the
    /// tap yet. Process restoration only covers restarts. Update the tap without interrupting IO.
    private func followProcesses(of source: AudioCaptureSource, appBundlePaths: [String],
                                 tap: AudioHardwareTap, initial: [AudioObjectID]) {
        processRefresh = Task.detached(priority: .utility) {
            var attached = Set(initial)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let current = Set(AudioSourceDiscovery.processObjects(for: source, appBundlePaths: appBundlePaths))
                guard current != attached, !Task.isCancelled else { continue }
                do {
                    let description = try tap.description
                    description.processes = Array(current)
                    try tap.setDescription(description)
                    attached = current
                } catch {
                    // Retry on the next pass if the process changed during the update.
                    PerfLog.shared.log("TAP_PROCESS_REFRESH_FAILED")
                }
            }
        }
    }

    func stop() {
        processRefresh?.cancel()
        processRefresh = nil
        isRunning = false

        if aggregateDeviceID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        ioProcID = nil
        aggregateDeviceID = kAudioObjectUnknown

        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = kAudioObjectUnknown
        resampler.reset()
        tapStreamFormat = nil
    }

    private func handleInputBufferList(
        _ inInputData: UnsafePointer<AudioBufferList>,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Float) -> Void
    ) {
        guard let sourceFormat = tapStreamFormat else { return }

        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
        guard let firstBuf = bufferList.first, firstBuf.mData != nil, firstBuf.mDataByteSize > 0 else { return }

        let bytesPerFrame = max(1, Int(sourceFormat.streamDescription.pointee.mBytesPerFrame))
        let frameCount = AVAudioFrameCount(Int(firstBuf.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0 else { return }

        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount) else { return }
        inputBuffer.frameLength = frameCount

        let dstList = UnsafeMutableAudioBufferListPointer(inputBuffer.mutableAudioBufferList)
        for idx in 0..<min(bufferList.count, dstList.count) {
            if let src = bufferList[idx].mData, let dst = dstList[idx].mData {
                let copyBytes = min(Int(bufferList[idx].mDataByteSize), Int(dstList[idx].mDataByteSize))
                memcpy(dst, src, copyBytes)
            }
        }

        if let converted = resampler.convertTo16kMono(inputBuffer) {
            onBuffer(converted.buffer, converted.level)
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
