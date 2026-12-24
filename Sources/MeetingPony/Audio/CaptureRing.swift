import Foundation
import Synchronization

/// Moves audio from a real-time IOProc to an ordinary thread without locks or allocation.
///
/// An IOProc runs on the HAL's real-time thread, and the HAL waits for it: anything slow there
/// (allocating, waiting for a lock another thread holds, copying a large array) loses audio once the
/// cycle's deadline passes, about 10 ms at 48 kHz. So an IOProc only copies samples into a slot here,
/// and a `CaptureDrain` does everything else on its own queue.
///
/// One producer and one consumer. Each slot holds up to `slotFrames` mono samples, with when and at
/// what rate they were captured.
final class CaptureRing: @unchecked Sendable {
    struct Packet {
        var frames = 0
        var sampleRate = 0.0
        /// Host time (mach ticks) of the IOProc cycle's first frame, and where in the cycle this packet starts.
        var cycleHostTime: UInt64 = 0
        var cycleOffset = 0
        /// Device sample time of this packet's first frame, or NaN. A jump means the device lost audio.
        var sampleTime = Double.nan
        /// Changes whenever the producer starts again (another device or a recreated tap), which
        /// restarts sample time.
        var session = 0
    }

    let slotFrames: Int
    let slotCount: Int
    private let samples: UnsafeMutablePointer<Float>
    private let packets: UnsafeMutablePointer<Packet>
    /// Packets written and read so far. Only the producer stores `produced`, only the consumer `consumed`.
    private let produced = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    /// The defaults (4 MB) hold about 20 seconds of 48 kHz audio in the usual 512-frame cycles.
    /// A longer cycle fills several slots.
    init(slotFrames: Int = 512, slotCount: Int = 2_048) {
        self.slotFrames = slotFrames
        self.slotCount = slotCount
        samples = .allocate(capacity: slotFrames * slotCount)
        samples.initialize(repeating: 0, count: slotFrames * slotCount)
        packets = .allocate(capacity: slotCount)
        packets.initialize(repeating: Packet(), count: slotCount)
    }

    deinit {
        samples.deallocate()
        packets.deinitialize(count: slotCount)
        packets.deallocate()
    }

    /// Packets lost because the consumer fell more than a ring behind.
    var droppedPackets: Int { dropped.load(ordering: .relaxed) }

    /// Producer side, safe on a real-time thread. `fill` writes `packet.frames` samples (at most
    /// `slotFrames`) into the slot. Returns false, dropping the packet, when the ring is full.
    @discardableResult
    func produce(_ packet: Packet, fill: (UnsafeMutablePointer<Float>) -> Void) -> Bool {
        let index = produced.load(ordering: .relaxed)
        guard index - consumed.load(ordering: .acquiring) < slotCount else {
            dropped.wrappingAdd(1, ordering: .relaxed)
            return false
        }
        let slot = index % slotCount
        fill(samples + slot * slotFrames)
        packets[slot] = packet
        produced.store(index + 1, ordering: .releasing)
        return true
    }

    /// Consumer side: hands every waiting packet to `body`, oldest first. Returns how many there were.
    @discardableResult
    func consume(_ body: (UnsafeBufferPointer<Float>, Packet) -> Void) -> Int {
        let start = consumed.load(ordering: .relaxed)
        let end = produced.load(ordering: .acquiring)
        var index = start
        while index < end {
            let slot = index % slotCount
            let packet = packets[slot]
            body(UnsafeBufferPointer(start: samples + slot * slotFrames, count: min(max(0, packet.frames), slotFrames)), packet)
            index += 1
            consumed.store(index, ordering: .releasing)
        }
        return index - start
    }

    /// Consumer side: discards all stale packets currently waiting in the ring. Returns how many were discarded.
    @discardableResult
    func discardPending() -> Int {
        let start = consumed.load(ordering: .relaxed)
        let end = produced.load(ordering: .acquiring)
        guard end > start else { return 0 }
        consumed.store(end, ordering: .releasing)
        return end - start
    }
}
