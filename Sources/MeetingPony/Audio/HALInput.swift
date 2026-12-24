import CoreAudio
import Foundation

/// The samples an input device's IOProc receives: its input streams' virtual format.
struct InputFormat: Equatable, Sendable {
    enum Sample: Equatable, Sendable {
        case float32, int16, int32

        var bytes: Int { self == .int16 ? 2 : 4 }
    }

    var sampleRate: Double
    var sample: Sample

    init(sampleRate: Double, sample: Sample) {
        self.sampleRate = sampleRate
        self.sample = sample
    }

    /// Nil for anything but linear PCM in a sample type the mixer reads.
    init?(_ description: AudioStreamBasicDescription) {
        guard description.mFormatID == kAudioFormatLinearPCM, description.mSampleRate > 0 else { return nil }
        let isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
        switch (isFloat, description.mBitsPerChannel) {
        case (true, 32): sample = .float32
        case (false, 16): sample = .int16
        case (false, 32): sample = .int32
        default: return nil
        }
        sampleRate = description.mSampleRate
    }

    /// The format of a device's first input stream, or nil if it has none it can capture.
    static func of(device: AudioObjectID) -> InputFormat? {
        let streams = (try? AudioHardwareDevice(id: device).streams) ?? []
        guard let input = streams.first(where: { (try? $0.direction) == .input }),
              let description = try? input.virtualFormat else { return nil }
        return InputFormat(description)
    }
}

enum AudioDevices {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    /// The system's default input device, if there is one.
    static func defaultInput() -> AudioObjectID? {
        guard let id = (try? AudioHardwareSystem.shared.defaultInputDevice)?.id, id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func name(of device: AudioObjectID) -> String {
        (try? AudioHardwareDevice(id: device).name) ?? "another microphone"
    }

    static func isAlive(_ device: AudioObjectID) -> Bool {
        (try? AudioHardwareDevice(id: device).isAlive) ?? false
    }
}

enum HALInputError: LocalizedError {
    case failedToCreateIOProc(OSStatus)
    case failedToStart(OSStatus)

    var errorDescription: String? {
        switch self {
        case .failedToCreateIOProc(let status): return "Could not register an audio input callback (OSStatus \(status))."
        case .failedToStart(let status): return "Could not start audio input (OSStatus \(status))."
        }
    }
}

/// An IOProc that mixes one device's input to mono and writes it to a `CaptureRing`.
///
/// It runs on that device alone, never paired with an output device. On a device that also plays
/// sound (a headset, a virtual call device) it marks itself input-only; the HAL may still hand it a
/// scratch output buffer, which it leaves silent. Stopping destroys the IOProc; a format change or
/// another device means a new `HALInputProc`.
final class HALInputProc {
    let device: AudioObjectID
    let format: InputFormat
    private var procID: AudioDeviceIOProcID?

    init(device: AudioObjectID, format: InputFormat, ring: CaptureRing, session: Int) throws {
        self.device = device
        self.format = format
        let rate = format.sampleRate
        let sample = format.sample
        var created: AudioDeviceIOProcID?
        // No dispatch queue: the HAL calls this on its real-time IO thread, where it must not
        // allocate, lock or wait. It only mixes into ring slots.
        let status = AudioDeviceCreateIOProcIDWithBlock(&created, device, nil) { _, input, inputTime, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let frames = Self.frameCount(buffers, bytesPerSample: sample.bytes)
            guard frames > 0 else { return }
            let time = inputTime.pointee
            let hostTime = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : mach_absolute_time()
            let sampleTime = time.mFlags.contains(.sampleTimeValid) ? time.mSampleTime : .nan
            var offset = 0
            while offset < frames {
                let count = min(ring.slotFrames, frames - offset)
                let packet = CaptureRing.Packet(frames: count, sampleRate: rate, cycleHostTime: hostTime, cycleOffset: offset,
                                                sampleTime: sampleTime + Double(offset), session: session)
                ring.produce(packet) { destination in
                    Self.mixToMono(buffers, sample: sample, from: offset, count: count, into: destination)
                }
                offset += count
            }
        }
        guard status == noErr, let created else { throw HALInputError.failedToCreateIOProc(status) }
        procID = created
        Self.useInputOnly(device: device, proc: created)
    }

    deinit { stop() }

    func start() throws {
        guard let procID else { return }
        let status = AudioDeviceStart(device, procID)
        guard status == noErr else { throw HALInputError.failedToStart(status) }
    }

    /// Stops the IOProc and destroys it. When this returns, it no longer runs.
    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// Frames in this cycle: the shortest of the input buffers.
    static func frameCount(_ buffers: UnsafeMutableAudioBufferListPointer, bytesPerSample: Int) -> Int {
        var frames = Int.max
        for i in 0..<buffers.count {
            let buffer = buffers[i]
            guard buffer.mData != nil && buffer.mNumberChannels > 0 else { continue }
            frames = min(frames, Int(buffer.mDataByteSize) / (Int(buffer.mNumberChannels) * bytesPerSample))
        }
        return frames == .max ? 0 : frames
    }

    /// Averages every channel of every input buffer (each interleaved, as IOProcs receive them)
    /// for frames `offset ..< offset + count` into `output`. Real-time safe.
    static func mixToMono(_ buffers: UnsafeMutableAudioBufferListPointer, sample: InputFormat.Sample,
                          from offset: Int, count: Int, into output: UnsafeMutablePointer<Float>) {
        output.update(repeating: 0, count: count)
        var channels = 0
        for b in 0..<buffers.count {
            let buffer = buffers[b]
            let width = Int(buffer.mNumberChannels)
            guard width > 0, let data = buffer.mData else { continue }
            channels += width
            switch sample {
            case .float32:
                let source = data.assumingMemoryBound(to: Float.self)
                for i in 0..<count {
                    let base = (offset + i) * width
                    var sum: Float = 0
                    for c in 0..<width { sum += source[base + c] }
                    output[i] += sum
                }
            case .int16:
                let source = data.assumingMemoryBound(to: Int16.self)
                for i in 0..<count {
                    let base = (offset + i) * width
                    var sum: Float = 0
                    for c in 0..<width { sum += Float(source[base + c]) * (1 / 32_768) }
                    output[i] += sum
                }
            case .int32:
                let source = data.assumingMemoryBound(to: Int32.self)
                for i in 0..<count {
                    let base = (offset + i) * width
                    var sum: Float = 0
                    for c in 0..<width { sum += Float(source[base + c]) * (1 / 2_147_483_648) }
                    output[i] += sum
                }
            }
        }
        if channels > 1 {
            let scale = 1 / Float(channels)
            for i in 0..<count { output[i] *= scale }
        }
    }

    /// Turns off the device's output streams for this IOProc, if the device has any.
    static func useInputOnly(device: AudioObjectID, proc: AudioDeviceIOProcID) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIOProcStreamUsage,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectHasProperty(device, &address),
              AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<AudioHardwareIOProcStreamUsage>.size else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
        let usage = raw.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        // The property is per IOProc: the struct names which one.
        usage.pointee.mIOProc = unsafeBitCast(proc, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return }
        let streams = Int(usage.pointee.mNumberStreams)
        guard streams > 0 else { return }
        let flagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn) ?? 12
        let isOn = (raw + flagsOffset).assumingMemoryBound(to: UInt32.self)
        for i in 0..<streams { isOn[i] = 0 }
        _ = AudioObjectSetPropertyData(device, &address, 0, nil, size, raw)
    }
}

/// A Core Audio property listener that removes itself reliably when cancelled or released.
///
/// Uses the C function-pointer API (`AudioObjectAddPropertyListener` / `Remove`) rather than
/// `AudioObjectAddPropertyListenerBlock`, because Swift closures bridged to Objective-C blocks
/// can fail pointer-identity matching on removal. A heap-allocated `Box` is retained for the
/// lifetime of the registration, invalidated before unregistering so no handler runs after
/// `cancel()`, and released after a short grace window so in-flight HAL callbacks cannot
/// dereference freed memory.
final class PropertyListener: @unchecked Sendable {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private let queue: DispatchQueue
        private var handler: (() -> Void)?

        init(queue: DispatchQueue, handler: @escaping () -> Void) {
            self.queue = queue
            self.handler = handler
        }

        func invalidate() {
            lock.withLock { handler = nil }
        }

        func notify() {
            let active = lock.withLock { handler != nil }
            guard active else { return }
            queue.async { [self] in
                let fn = lock.withLock { handler }
                fn?()
            }
        }
    }

    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        guard let clientData else { return noErr }
        let box = Unmanaged<Box>.fromOpaque(clientData).takeUnretainedValue()
        box.notify()
        return noErr
    }

    private let lock = NSLock()
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let box: Box
    private var context: UnsafeMutableRawPointer?

    init?(object: AudioObjectID, selector: AudioObjectPropertySelector,
          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          queue: DispatchQueue, handler: @escaping () -> Void) {
        self.object = object
        self.address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let box = Box(queue: queue, handler: handler)
        self.box = box
        let retained = Unmanaged.passRetained(box).toOpaque()
        guard AudioObjectAddPropertyListener(object, &address, Self.proc, retained) == noErr else {
            Unmanaged<Box>.fromOpaque(retained).release()
            return nil
        }
        self.context = retained
    }

    deinit { cancel() }

    func cancel() {
        let removed: UnsafeMutableRawPointer? = lock.withLock {
            guard let existing = context else { return nil }
            context = nil
            return existing
        }
        guard let removed else { return }
        box.invalidate()
        var addr = address
        _ = AudioObjectRemovePropertyListener(object, &addr, Self.proc, removed)
        // Release the unmanaged reference after a short grace period so any HAL notification
        // already in flight on Core Audio's internal queue cannot use-after-free.
        let addressValue = UInt(bitPattern: removed)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0) {
            if let ptr = UnsafeMutableRawPointer(bitPattern: addressValue) {
                Unmanaged<Box>.fromOpaque(ptr).release()
            }
        }
    }
}
