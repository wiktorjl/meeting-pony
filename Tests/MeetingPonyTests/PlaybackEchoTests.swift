import Foundation
import Testing
@testable import MeetingPony

struct PlaybackEchoTests {
    private let system = SpeakerProfile(label: "Alex", colorHex: "#FF5500")
    private let room = SpeakerProfile(label: "Alex", colorHex: "#22C55E")

    private func line(_ text: String, _ start: Double, _ end: Double, mic: Bool = false) -> TranscriptSegment {
        TranscriptSegment(speakerId: mic ? room.id : system.id, text: text, startTime: start,
                          endTime: end, source: mic ? .localMicrophone : .remoteCall)
    }

    private func event(_ text: String, _ start: Double, _ end: Double, final: Bool = false, turn: Int = 0) -> LiveTranscriptionEvent {
        LiveTranscriptionEvent(text: text, startTime: start, endTime: end, isFinal: final, confidence: nil, utterance: turn)
    }

    @Test func twoInputsWithDifferentSentenceBoundariesInEitherOrder() throws {
        let digital = [
            line("So let me explain how it works.", 53.72, 55),
            line("Director is basically like your own clone, it works.", 55, 57.64),
            line("exactly like you do on your own projects, right?", 57.74, 60.14),
            line("It learns how you work, how you prompt.", 60.14, 63.82)
        ]
        let mic = [
            line("So let me explain how it works.", 53.76, 55.04, mic: true),
            line("Director is basically like your own clone.", 55.12, 57.04, mic: true),
            line("It works exactly like you do on your own projects.", 57.04, 60, mic: true),
            line("Right?", 60.04, 60.2, mic: true),
            line("It learns how you work, how you prompt.", 60.2, 63.8, mic: true)
        ]
        for arrival in [mic + digital, digital + mic] {
            var meeting = MeetingRecord()
            for value in arrival {
                if meeting.speaker(for: value.speakerId) == nil { meeting.speakers.append(value.source == .remoteCall ? system : room) }
                meeting.segments.append(value)
                meeting.segments.sort { $0.startTime < $1.startTime }
                meeting.hidePlaybackEchoes(near: value.startTime...value.endTime)
            }
            #expect(meeting.segments == digital)
            #expect(meeting.speakers.map(\.id) == [system.id])
            #expect(meeting.microphoneEchoes?.lines.count == mic.count)
            let data = try JSONEncoder().encode(meeting)
            var reloaded = try JSONDecoder().decode(MeetingRecord.self, from: data)
            reloaded.restorePlaybackEchoes()
            #expect(Set(reloaded.segments) == Set(arrival))
            #expect(Set(reloaded.speakers.map(\.id)) == [system.id, room.id])
            let hiddenAgain = reloaded.hidePlaybackEchoes()
            #expect(hiddenAgain == nil)
        }
    }

    @Test func preserveInterjectionsCorrectionsAndRealRepetitions() {
        var edited = line("We should send the report on Friday.", 1.1, 3.1, mic: true)
        edited.reviewed = true
        let lines = [
            line("We should send the report on Friday.", 1, 3), edited,
            line("I'll call the client on Wednesday.", 1.2, 3.1, mic: true),
            line("We should not send the report on Friday.", 1.2, 3.2, mic: true),
            line("We should send the report on Thursday.", 1.2, 3.2, mic: true),
            line("We should send the report on Friday at 3.", 1.2, 3.2, mic: true),
            line("We should send the report on Friday. I'll handle it.", 1.3, 3.8, mic: true),
            line("Now let's talk about something else.", 3.2, 5.3),
            line("We should send the report on Friday.", 3.2, 5.2, mic: true),
            line("We should send the report on Friday.", 6, 8),
            line("Yes.", 9, 9.3), line("Yes!", 9.05, 9.4, mic: true),
            line("We should not send the report on Friday.", 12, 15),
            line("We should send the report on Friday.", 12.1, 15.1, mic: true)
        ]
        var meeting = MeetingRecord(speakers: [system, room], segments: lines)
        meeting.hidePlaybackEchoes()
        #expect(meeting.segments.map(\.id) == lines.map(\.id))
    }

    @Test func shortEchoNeedsNearbyEvidenceFromTheSameMicSpeaker() {
        var reply = line("Right.", 3, 3.3, mic: true)
        reply.speakerId = UUID()
        let lines = [line("And now we'll review the release plan. Right?", 1, 3.4),
                     line("And now we’ll review the release plan!", 1.1, 3, mic: true), reply]
        var meeting = MeetingRecord(speakers: [system, room], segments: lines)
        meeting.hidePlaybackEchoes()
        #expect(meeting.segments.map(\.id) == [lines[0].id, reply.id])
    }

    @Test func liveCopiesFollowSystemAcrossWindowBoundaries() throws {
        let local = event("you think, how you make decisions. So it is a clear example, right?", 14, 19)
        var input = LivePlayback()
        input.local(local)
        let first = input.overlapsPlayback(local)
        #expect(!first)
        input.system(event("It learns how you work, how you prompt how you think, how you make decisions.", 11, 16, final: true))
        input.system(event("So it is a clear example, right? A lot", 16, 19.5, turn: 1))
        let pending = try #require(input.microphone)
        let duplicate = input.overlapsPlayback(pending)
        #expect(duplicate)
        let localAside = input.overlapsPlayback(event("Wait, I have a question about that", 16, 19))
        #expect(!localAside)
        input.pause()
        #expect(input.microphone == nil)
        let afterPause = input.overlapsPlayback(event("So it is a clear example, right?", 19.5, 22))
        #expect(!afterPause)
    }

    @MainActor @Test func archivedCopiesStayRecoverableButOutOfNotesHistoryAndExports() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let identity = UUID()
        var a = system, b = room
        a.profileLink = .linked(identity)
        b.profileLink = .linked(identity)
        let text = "I will deliver the final report on Friday."
        let source = line(text, 0, 2)
        let copy = line(text, 0.05, 2.05, mic: true)
        var original = MeetingRecord(speakers: [a,b], segments: [source,copy])
        original.liveNotes = MeetingNotes.updating(nil, from: original, english: false)
        store.save(original)
        store.flushNow()

        let controller = MeetingController(store: store)
        await controller.drainNotes(for: original.id)
        let filtered = try #require(controller.selectedMeeting)
        #expect(filtered.segments.map(\.id) == [source.id])
        #expect(filtered.liveNotes?.processed == 1)
        #expect(filtered.liveNotes?.active(.action).count == 1)
        #expect(filtered.report(.actions).citations.map(\.segmentID) == [source.id])
        #expect(filtered.formattedTranscriptText().components(separatedBy: text).count == 2)
        #expect(filtered.exportMarkdown().components(separatedBy: "## Transcript").last?.components(separatedBy: text).count == 2)
        #expect(controller.speakerHistory.recordings(for: identity).flatMap(\.turns).map(\.id) == [source.id])
        store.flushNow()
        let restored = MeetingController(store: store)
        restored.toggleMicrophoneEchoes(meetingID: original.id)
        await restored.drainNotes(for: original.id)
        store.flushNow()
        let reopened = MeetingController(store: store)
        #expect(reopened.selectedMeeting?.segments.map(\.id) == [source.id, copy.id])
        #expect(reopened.selectedMeeting?.speakers.count == 2)
        #expect(reopened.selectedMeeting?.liveNotes?.processed == 2)
        reopened.toggleMicrophoneEchoes(meetingID: original.id)
        await reopened.drainNotes(for: original.id)
        #expect(reopened.selectedMeeting?.segments.map(\.id) == [source.id])
        store.flushNow()
    }

    @Test func paragraphsKeepOriginalIdsAndClicksAndSplitAtRealChanges() throws {
        let a = line("Ready 👋?", 0, 1), b = line("Let's start.", 1, 2), c = line("Over to you.", 2, 3)
        let turn = line("Here is my update.", 3, 4, mic: true)
        let later = line("And one more thing.", 10, 12, mic: true)
        let grouped = TranscriptParagraph.group([a,b,c,turn,later])
        #expect(grouped.map(\.id) == [a.id, turn.id, later.id])
        let first = try #require(grouped.first)
        #expect(first.last.id == c.id)
        #expect(first.sentence(at: a.text.utf16.count + 3).line.id == b.id)
        #expect(first.sentence(at: a.text.utf16.count + 3).offset == 2)
        #expect(TranscriptParagraph.group([a,b,c], target: b.id).map(\.id) == [a.id,b.id,c.id])
        #expect(TranscriptParagraph.group([a,b,c], unidentified: [system.id]).count == 3)
        var flagged = b
        flagged.uncertainWords = ["start"]
        #expect(TranscriptParagraph.group([a,flagged,c]).count == 3)
        #expect(TranscriptParagraph.group(Array(repeating: [a,b,c], count: 20).flatMap { $0 }).allSatisfy { $0.lines.count <= 5 })
    }
}
