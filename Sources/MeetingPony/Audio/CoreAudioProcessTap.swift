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
        if source.isAllSystemAudio {
            let excludeList: [AudioObjectID] = myProcessObject.map { [$0] } ?? []
            tapDescription = CATapDescription(monoGlobalTapButExcludeProcesses: excludeList)
        } else if let bundleID = source.bundleIdentifier {
            // macOS 26 supports bundleIDs directly so taps survive process restarts & capture helper processes (e.g. Chrome Audio Service)
            tapDescription = CATapDescription(monoMixdownOfProcesses: [])
            tapDescription.bundleIDs = bundleID == ZoomAudioActivity.client ? ZoomAudioActivity.bundleIDs : [bundleID]
            tapDescription.isProcessRestoreEnabled = true
            if bundleID == ZoomAudioActivity.client {
                // Zoom can hand the call to a separate process. Resolve current
                // IDs on every start/resume and retain the bundle IDs for restarts.
                tapDescription.processes = ZoomAudioActivity.processes().map { $0.0.id }
            } else if let objID = source.audioProcessObjectID ?? (source.pid.flatMap { AudioSourceDiscovery.processObjectID(forPID: $0) }) {
                tapDescription.processes = [objID]
            }
        } else if let objID = source.audioProcessObjectID {
            tapDescription = CATapDescription(monoMixdownOfProcesses: [objID])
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

        // Read default output device UID for clock synchronization
        let outputUID = Self.defaultOutputDeviceUID()

        let tapUID = tapDescription.uuid.uuidString
        let aggUID = "com.meetingpony.tap.aggregate.\(UUID().uuidString)"
        var aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Meeting Pony Tap Device",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapUID,
                    kAudioSubTapDriftCompensationKey as String: true
                ]
            ]
        ]

        if let outputUID {
            aggDict[kAudioAggregateDeviceMainSubDeviceKey as String] = outputUID
            aggDict[kAudioAggregateDeviceSubDeviceListKey as String] = [
                [kAudioSubDeviceUIDKey as String: outputUID]
            ]
        }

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
    }

    func stop() {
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

    private static func defaultOutputDeviceUID() -> String? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return nil
        }

        var uid: CFString?
        var uidSize = UInt32(MemoryLayout<CFString?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, ptr)
        }
        guard status == noErr, let cfUID = uid else { return nil }
        return cfUID as String
    }
}
