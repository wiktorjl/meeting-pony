import Foundation
import Testing
@testable import MeetingPony

struct TranscriptCorrectionTests {
    @Test func keepsSpeechAppendedDuringEditingAndIgnoresInvalidDrafts() {
        let original = "Open t-free code."
        var turn = TranscriptSegment(speakerId: UUID(), text: original, startTime: 5, endTime: 7)
        #expect(turn.correctedText(replacing: original, with: "  \n") == nil)
        #expect(turn.correctedText(replacing: original, with: original) == nil)
        turn.text += " I’ll share my screen."
        #expect(turn.correctedText(replacing: original, with: "  Open T3 code.\n")
                == "Open T3 code. I’ll share my screen.")
        #expect(turn.correctedText(replacing: "An older draft", with: "Incorrect") == nil)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func correctionsPersistAndUpdateHistoryWithoutChangingAttribution() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let controller = MeetingController(store: store)
        let profileID = UUID()
        var speaker = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
        speaker.profileLink = .linked(profileID)
        let turn = TranscriptSegment(speakerId: speaker.id, text: "t-free code", startTime: 42, endTime: 46,
                                     timestamp: Date(timeIntervalSince1970: 100), source: .importedAudio, confidence: 0.7)
        let meeting = MeetingRecord(speakers: [speaker], segments: [turn])
        let other = MeetingRecord(speakers: [speaker], segments: [turn])
        controller.meetings = [meeting, other]
        #expect(controller.speakerHistory.recordings(for: profileID, matching: "T3 code").isEmpty)

        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        controller.correctTranscript(meetingID: meeting.id, segmentID: turn.id,
                                     replacing: turn.text, with: "T3 code", undoManager: undo)
        undo.endUndoGrouping()
        var corrected = turn
        corrected.text = "T3 code"
        #expect(controller.meetings[0].segments == [corrected])
        #expect(controller.meetings[1].segments == [turn])
        #expect(controller.speakerHistory.recordings(for: profileID, matching: "T3 code").map(\.id) == [meeting.id])
        #expect(controller.speakerHistory.recordings(for: profileID, matching: "t-free").map(\.id) == [other.id])
        store.flushNow()
        let reloaded = try #require(store.loadAll().first)
        #expect(reloaded.segments == [corrected])
        #expect(reloaded.speakers == [speaker])
        #expect(reloaded.formattedTranscriptText() == "[00:42] Alex: T3 code")
        #expect(reloaded.exportMarkdown().contains("**[00:42] Alex:** T3 code"))

        controller.meetings[0].segments[0].text += " Next sentence."
        undo.undo()
        #expect(controller.meetings[0].segments[0].text == "t-free code Next sentence.")
        undo.redo()
        #expect(controller.meetings[0].segments[0].text == "T3 code Next sentence.")
        store.flushNow()
        #expect(store.loadAll().first?.segments.first?.text == "T3 code Next sentence.")
    }
}
