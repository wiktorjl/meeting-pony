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
        corrected.reviewed = true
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
        #expect(controller.meetings[0].segments[0].needsReview)
        undo.redo()
        #expect(controller.meetings[0].segments[0].text == "T3 code Next sentence.")
        store.flushNow()
        #expect(store.loadAll().first?.segments.first?.text == "T3 code Next sentence.")
    }

    /// Translates one superseded wording slowly and fails for everything else.
    private struct ScriptedTranslator: LiveTextTranslating {
        struct Unavailable: Error {}

        func availability(for localeIdentifier: String) async -> (sourceIdentifier: String?, state: TranslationAvailabilityState) {
            ("pl", .installed)
        }

        func translate(_ text: String, fromLocale localeIdentifier: String) async throws -> String {
            guard text == "Nowy tekst" else { throw Unavailable() }
            try await Task.sleep(for: .milliseconds(200))
            return "New text"
        }
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func editsNeverLeaveATranslationOfOldWording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let controller = MeetingController(store: store, translator: ScriptedTranslator())
        let speaker = SpeakerProfile(label: "Ola", colorHex: SpeakerProfile.palette[0])
        let line = TranscriptSegment(speakerId: speaker.id, text: "Stary tekst", translatedText: "Old text",
                                     startTime: 0, endTime: 2)
        let meeting = MeetingRecord(speakers: [speaker], segments: [line],
                                    languageIdentifier: "pl_PL", translationTargetLanguage: "en")
        controller.meetings = [meeting]

        controller.correctTranscript(meetingID: meeting.id, segmentID: line.id, replacing: "Stary tekst", with: "Nowy tekst")
        #expect(controller.meetings[0].segments[0].translatedText == nil)
        // Edit again while the first wording is still being translated, and let that translation fail.
        controller.correctTranscript(meetingID: meeting.id, segmentID: line.id, replacing: "Nowy tekst", with: "Ostatni tekst")
        await controller.drainPendingTranslations()

        let edited = controller.meetings[0]
        #expect(edited.segments[0].text == "Ostatni tekst" && edited.segments[0].translatedText == nil)
        let english = edited.exportMarkdown(englishOnly: true)
        #expect(english.contains("Ostatni tekst") && !english.contains("Old text") && !english.contains("New text"))
        #expect(edited.editedAt != nil)

        // A translated line is translated again after an edit even if the meeting never
        // recorded a target language.
        let older = MeetingRecord(speakers: [speaker], segments: [line], languageIdentifier: "pl_PL")
        controller.meetings = [older]
        controller.correctTranscript(meetingID: older.id, segmentID: line.id, replacing: "Stary tekst", with: "Nowy tekst")
        await controller.drainPendingTranslations()
        #expect(controller.meetings[0].segments[0].translatedText == "New text")
    }
}
