import Testing
@testable import MeetingPony

/// The speaker activity model keeps a limited history of frames. A time outside it must find
/// nothing, rather than borrow a frame (and the speaker) from another moment.
struct SpeakerActivityWindowTests {
    /// Quarter-second frames; the history starts at 5 s (frame 20) and holds 10 s (40 frames).
    private func frames(_ start: Double, _ end: Double) -> Range<Int>? {
        SpeakerActivityStream.retainedFrames(from: start, to: end, frameSeconds: 0.25, baseFrame: 20, available: 40)
    }

    @Test func timesMapOnlyToRetainedFrames() {
        #expect(frames(6, 6.5) == 4..<6)
        #expect(frames(6.05, 6.1) == 4..<5)   // a very short word still gets a frame
        #expect(frames(4.5, 5.5) == 0..<2)    // partly retained
        #expect(frames(1, 2) == nil)          // already dropped: this used to read frame 0
        #expect(frames(4.5, 4.75) == nil)
        #expect(frames(15.5, 16) == nil)      // not processed yet
    }
}
