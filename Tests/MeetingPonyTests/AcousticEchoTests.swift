import Foundation
import Testing
@testable import MeetingPony

struct AcousticEchoTests {
    @Test func delayedEchoVersusIndependentSpeech() {
        var seed: UInt64 = 35
        let call: [Float] = (0..<32_000).map { _ in
            seed = seed &* 6364136223846793005 &+ 1
            return Float(seed >> 40) / 16_777_216 - 0.5
        }
        let echo = call[2_800..<18_800].map { $0 * 0.35 }
        #expect(AcousticEchoDetector.matches(mic: echo, reference: call))
        var mixed = echo
        for i in 5_000..<10_000 { mixed[i] += call[i + 17_000] }
        #expect(!AcousticEchoDetector.matches(mic: mixed, reference: call))
        var quietInterjection = echo
        for i in 4_800..<9_600 { quietInterjection[i] += 0.20 * call[i + 17_000] }
        #expect(!AcousticEchoDetector.matches(mic: quietInterjection, reference: call))
        #expect(!AcousticEchoDetector.matches(mic: echo.reversed(), reference: call))
        #expect(!AcousticEchoDetector.matches(mic: Array(repeating: 0, count: 16_000), reference: call))
    }
}
