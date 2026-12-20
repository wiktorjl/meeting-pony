import Foundation
import Testing
@testable import MeetingPony

/// Word-level speaker attribution of one finalized sentence, given the speaker activity model's output.
struct SpeakerTurnTests {
    /// Seconds of detected speech per speaker slot between two times, like `SpeakerActivityStream.slotMass`.
    /// Each interval is (slot, from, to, probability).
    private func activity(_ intervals: [(Int, Double, Double, Float)]) -> (TimeInterval, TimeInterval) -> [Float] {
        { start, end in
            var mass = [Float](repeating: 0, count: 8)
            for (slot, from, to, probability) in intervals {
                let overlap = min(end, to) - max(start, from)
                if overlap > 0 { mass[slot] += Float(overlap) * probability }
            }
            return mass
        }
    }

    private func sentence(_ words: [(String, Double, Double)]) -> LiveTranscriptionEvent {
        LiveTranscriptionEvent(text: words.map(\.0).joined(), startTime: words.first!.1, endTime: words.last!.2,
                               isFinal: true, confidence: nil,
                               words: words.map { TimedWord(text: $0.0, start: $0.1, end: $0.2) })
    }

    @Test func silenceAndTiedVoicesDoNotInheritThePreviousIdentity() {
        let diarizer = VoiceDiarizer()
        let line = sentence([("I agree.", 0.0, 1.0)])
        _ = diarizer.assignSpeakers(for: line, slotMass: activity([(1, 0, 1, 1)]))
        for evidence in [activity([]), activity([(0, 0, 1, 1), (1, 0, 1, 1)])] {
            let result = diarizer.assignSpeakers(for: line, slotMass: evidence)
            #expect(result.first?.speaker.isUnidentified == true)
        }
    }

    @Test func unsupportedTailCannotBecomeThePreviousSpeakersCommitment() throws {
        let event = sentence([("Any volunteers?", 0, 1), (" I'll do it.", 2, 3)])
        let pieces = VoiceDiarizer().assignSpeakers(for: event, slotMass: activity([(1, 0, 1, 1)]))
        try #require(pieces.count == 2)
        #expect(pieces[0].speaker.isUnidentified != true)
        #expect(pieces[1].speaker.isUnidentified == true)
        #expect(pieces[1].text == "I'll do it.")
    }

    @Test func clearShortReplyKeepsItsOwnSpeaker() {
        // Speech often puts a question and a one-word answer in the same sentence.
        let event = sentence([("Can", 0.0, 0.3), (" we", 0.3, 0.5), (" ship", 0.5, 0.8), (" it?", 0.8, 1.1),
                              (" Yes.", 1.3, 1.6)])
        let pieces = VoiceDiarizer().assignSpeakers(for: event, slotMass: activity([(0, 0, 1.15, 1), (1, 1.3, 1.6, 1)]))
        #expect(pieces.map(\.text) == ["Can we ship it?", "Yes."])
        #expect(pieces[0].speaker.id != pieces[1].speaker.id)
        #expect(pieces[1].startTime == 1.3)
    }

    @Test func shortFlipUnderAnotherVoiceIsSmoothed() {
        // A second voice that only overlaps one word is crosstalk, not a turn.
        let event = sentence([("We", 0.0, 0.2), (" found", 0.2, 0.5), (" one", 0.5, 0.7), (" bug.", 0.7, 1.0)])
        let pieces = VoiceDiarizer().assignSpeakers(
            for: event, slotMass: activity([(0, 0, 0.55, 1), (0, 0.65, 1.0, 1), (1, 0.5, 0.7, 1)]))
        #expect(pieces.map(\.text) == ["We found one bug."])
    }

    @Test func faintShortFlipIsSmoothed() {
        // The model is unsure about one word: keep it with the person speaking around it.
        let event = sentence([("Let's", 0.0, 0.3), (" meet", 0.3, 0.6), (" at", 0.6, 0.8), (" noon.", 0.8, 1.2)])
        let pieces = VoiceDiarizer().assignSpeakers(
            for: event, slotMass: activity([(0, 0, 0.6, 1), (1, 0.6, 0.8, 0.5), (0, 0.8, 1.2, 1)]))
        #expect(pieces.map(\.text) == ["Let's meet at noon."])
    }

    @Test func longerTurnsSplitTheSentence() {
        let event = sentence([("I'll", 0.0, 0.3), (" send", 0.3, 0.6), (" it.", 0.6, 0.9),
                              (" Thanks,", 1.2, 1.6), (" that", 1.6, 1.8), (" helps.", 1.8, 2.3)])
        let pieces = VoiceDiarizer().assignSpeakers(for: event, slotMass: activity([(2, 0, 0.95, 1), (5, 1.15, 2.3, 1)]))
        #expect(pieces.map(\.text) == ["I'll send it.", "Thanks, that helps."])
        #expect(Set(pieces.map(\.speaker.id)).count == 2)
    }
}
