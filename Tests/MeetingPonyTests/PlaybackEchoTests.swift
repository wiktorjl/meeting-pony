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

    @Test func rapidSpeakerCutMontageHidesAllPlaybackEchoesAndPreservesRealRepeats() {
        let cleo = SpeakerProfile(label: "Cleo Abrams", colorHex: "#FF5500")
        let s2 = SpeakerProfile(label: "Speaker 2", colorHex: "#2D7FF9")
        let s3 = SpeakerProfile(label: "Speaker 3", colorHex: "#EAB308")
        let s4 = SpeakerProfile(label: "Speaker 4", colorHex: "#22C55E")
        let s5 = SpeakerProfile(label: "Speaker 5", colorHex: "#8E8E98")
        let s6 = SpeakerProfile(label: "Speaker 6", colorHex: "#06B6D4")
        let s7 = SpeakerProfile(label: "Speaker 7", colorHex: "#F97316")
        let r1 = SpeakerProfile(label: "Room Speaker 1", colorHex: "#22C55E")
        let r2 = SpeakerProfile(label: "Room Speaker 2", colorHex: "#A855F7")
        let r3 = SpeakerProfile(label: "Room Speaker 3", colorHex: "#06B6D4")
        let r4 = SpeakerProfile(label: "Room Speaker 4", colorHex: "#F97316")

        func seg(_ sp: SpeakerProfile, _ text: String, _ start: Double, _ end: Double, mic: Bool = false) -> TranscriptSegment {
            TranscriptSegment(speakerId: sp.id, text: text, startTime: start, endTime: end,
                              source: mic ? .localMicrophone : .remoteCall)
        }

        let digital = [
            seg(cleo, "This is the biggest launch since ChatGPT.", 0.00, 2.16),
            seg(cleo, "It's called Muse.", 2.16, 3.28),
            seg(s5, "Muse.", 3.28, 3.76),
            seg(s2, "Muse.", 3.76, 4.32),
            seg(s2, "It", 4.32, 4.48),
            seg(s3, "has a tech world buzzing with", 4.48, 6.00),
            seg(s4, "5 million downloads in 22 days.", 6.16, 8.16),
            seg(s6, "chat GPT", 9.10, 9.98),
            seg(cleo, "and he built it.", 10.14, 11.42),
            seg(cleo, "Most people are using AI to answer questions, basically glorified Google search.", 11.42, 15.42),
            seg(cleo, "This is something", 15.42, 15.98),
            seg(cleo, "Totally different.", 16.26, 17.22),
            seg(cleo, "It's an AI", 17.22, 17.94),
            seg(s2, "agent built for everyday life.", 17.94, 19.86),
            seg(s5, "We believe that Muse will make you money.", 19.86, 22.34),
            seg(s5, "One guy had Muse help.", 22.34, 23.54),
            seg(s7, "plan a weekend away with his wife.", 23.70, 25.22),
            seg(cleo, "It can make phone calls.", 25.22, 26.58),
        ]
        let mic = [
            seg(r1, "The biggest launch since Chat GPT.", 0.24, 2.16, mic: true),
            seg(r1, "It's called Muse.", 2.16, 3.28, mic: true),
            seg(r2, "Muse.", 3.68, 4.24, mic: true),
            seg(r2, "It", 4.24, 4.32, mic: true),
            seg(r3, "has a tech world buzzing at 5", 4.40, 6.40, mic: true),
            seg(r4, "million downloads in 22 days.", 6.40, 8.16, mic: true),
            seg(r3, "Chat GPT.", 9.10, 10.14, mic: true),
            seg(r1, "And he built it.", 10.14, 11.42, mic: true),
            seg(r1, "Most people are using AI to answer questions, basically glorified Google search.", 11.42, 15.42, mic: true),
            seg(r1, "This is something totally different.", 15.42, 17.02, mic: true),
            seg(r1, "It's an AI", 17.22, 17.94, mic: true),
            seg(r2, "agent.", 17.94, 18.50, mic: true),
            seg(r2, "Built for everyday life.", 18.50, 19.86, mic: true),
            seg(r2, "We believe that Muse will make you money.", 19.86, 22.42, mic: true),
            seg(r2, "One guy had Muse help paint a weekend away with his wife.", 22.42, 25.06, mic: true),
            seg(r2, "It", 25.06, 25.22, mic: true),
            seg(r1, "can make fun.", 25.22, 25.78, mic: true),
            seg(r1, "Phone calls.", 25.94, 26.66, mic: true),
        ]

        var meeting = MeetingRecord(
            speakers: [cleo, s2, s3, s4, s5, s6, s7, r1, r2, r3, r4],
            segments: (digital + mic).sorted { $0.startTime < $1.startTime }
        )
        meeting.hidePlaybackEchoes()

        #expect(meeting.segments.map(\.id) == digital.map(\.id))
        #expect(meeting.microphoneEchoes?.lines.count == mic.count)
        #expect(Set(meeting.speakers.map(\.id)) == Set([cleo, s2, s3, s4, s5, s6, s7].map(\.id)))
    }

    @Test func recognizesSpelledNumbersFourWordNearMatchesAndTrailingTypoPairs() {
        let host = SpeakerProfile(label: "Host", colorHex: "#FF5500")
        let room1 = SpeakerProfile(label: "Room Speaker 1", colorHex: "#22C55E")
        let room2 = SpeakerProfile(label: "Room Speaker 2", colorHex: "#2D7FF9")
        func seg(_ sp: SpeakerProfile, _ text: String, _ start: Double, _ end: Double, mic: Bool = false) -> TranscriptSegment {
            TranscriptSegment(speakerId: sp.id, text: text, startTime: start, endTime: end,
                              source: mic ? .localMicrophone : .remoteCall)
        }
        let digital = [
            seg(host, "to an AI provider.", 16.86, 18.94),
            seg(host, "So you open your terminal and type the magic word.", 18.94, 23.02),
            seg(host, "For $200, your brain can finally take a vacation.", 26.86, 31.50),
            seg(host, "Now you have a superpower.", 36.86, 39.34),
            seg(host, "With this power, you can make the world a better place.", 39.38, 43.38),
        ]
        let mic = [
            seg(room1, "AI providers.", 17.26, 18.94, mic: true),
            seg(room1, "So you open your terminal and type the magic word.", 18.94, 23.98, mic: true),
            seg(room1, "For two hundred dollars, your brain can finally take a vacation.", 26.74, 32.02, mic: true),
            seg(room2, "Now you have a superpower.", 36.70, 39.26, mic: true),
            seg(room2, "With this power, we", 39.26, 40.46, mic: true),
        ]
        var meeting = MeetingRecord(
            speakers: [host, room1, room2],
            segments: (digital + mic).sorted { $0.startTime < $1.startTime }
        )
        meeting.hidePlaybackEchoes()
        #expect(meeting.segments.map(\.id) == digital.map(\.id))
        #expect(meeting.microphoneEchoes?.lines.count == mic.count)
    }

    @Test func standaloneBackchannelFromAnotherMicSpeakerSurvivesSpeakerCutAndAcousticEvidenceOnlyPromotesTextMatches() {
        let remoteA = SpeakerProfile(label: "Speaker 1", colorHex: "#FF5500")
        let remoteB = SpeakerProfile(label: "Speaker 2", colorHex: "#2D7FF9")
        let micA = SpeakerProfile(label: "Room Speaker 1", colorHex: "#22C55E")
        let micB = SpeakerProfile(label: "Room Speaker 2", colorHex: "#EAB308")
        func seg(_ sp: SpeakerProfile, _ text: String, _ start: Double, _ end: Double, mic: Bool = false) -> TranscriptSegment {
            TranscriptSegment(speakerId: sp.id, text: text, startTime: start, endTime: end,
                              source: mic ? .localMicrophone : .remoteCall)
        }

        let sys1 = seg(remoteA, "We should ship this build on Friday.", 1.0, 3.0)
        let sys2 = seg(remoteB, "Right?", 3.0, 3.4)
        let echo1 = seg(micA, "We should ship this build on Friday.", 1.05, 3.05, mic: true)
        let humanReply = seg(micB, "Right.", 3.05, 3.35, mic: true)
        let unrelatedWithAcoustic = seg(micB, "Wait, hold on a second.", 1.1, 2.9, mic: true)
        let shortEchoWithAcoustic = seg(micB, "Right.", 3.05, 3.35, mic: true)

        var meeting = MeetingRecord(
            speakers: [remoteA, remoteB, micA, micB],
            segments: [sys1, echo1, unrelatedWithAcoustic, sys2, humanReply]
        )
        meeting.hidePlaybackEchoes(acousticMatches: [unrelatedWithAcoustic.id])
        #expect(meeting.segments.map(\.id) == [sys1.id, unrelatedWithAcoustic.id, sys2.id, humanReply.id])

        var acousticConfirmed = MeetingRecord(
            speakers: [remoteB, micB],
            segments: [sys2, shortEchoWithAcoustic]
        )
        acousticConfirmed.hidePlaybackEchoes(acousticMatches: [shortEchoWithAcoustic.id])
        #expect(acousticConfirmed.segments.map(\.id) == [sys2.id])
    }

    @MainActor @Test func partiallyFilteredSavedMeetingIsRefilteredOnLoadUnlessRestored() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)

        let remote = SpeakerProfile(label: "Cleo", colorHex: "#FF5500")
        let room1 = SpeakerProfile(label: "Room Speaker 1", colorHex: "#22C55E")
        let s1 = TranscriptSegment(speakerId: remote.id, text: "This is the biggest launch since ChatGPT.", startTime: 0, endTime: 2.16, source: .remoteCall)
        let s2 = TranscriptSegment(speakerId: remote.id, text: "Most people use AI for search.", startTime: 2.2, endTime: 5.0, source: .remoteCall)
        let leaked = TranscriptSegment(speakerId: room1.id, text: "The biggest launch since Chat GPT.", startTime: 0.24, endTime: 2.16, source: .localMicrophone)
        let alreadyHidden = TranscriptSegment(speakerId: room1.id, text: "Most people use AI for search.", startTime: 2.2, endTime: 5.0, source: .localMicrophone)

        var saved = MeetingRecord(speakers: [remote, room1], segments: [s1, leaked, s2])
        saved.microphoneEchoes = MicrophoneEchoes(lines: [alreadyHidden], speakers: [], restored: false)
        saved.liveNotes = MeetingNotes.updating(nil, from: saved, english: false)
        store.save(saved)
        store.flushNow()

        let controller = MeetingController(store: store)
        await controller.drainNotes(for: saved.id)
        let loaded = try #require(controller.selectedMeeting)
        #expect(loaded.segments.map(\.id) == [s1.id, s2.id])
        #expect(loaded.microphoneEchoes?.lines.count == 2)
        #expect(loaded.speakers.map(\.id) == [remote.id])
    }

    @MainActor @Test func micSpeakerLabelsDoNotCollideWithHiddenEchoSpeakers() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = MeetingController(store: MeetingStore(directoryURL: directory))

        let r1 = SpeakerProfile(label: "Room Speaker 1", colorHex: SpeakerProfile.localUserColorHex)
        let r2 = SpeakerProfile(label: "Room Speaker 2", colorHex: "#2D7FF9")
        let hiddenR3 = SpeakerProfile(label: "Room Speaker 3", colorHex: "#EAB308")
        var meeting = MeetingRecord(speakers: [r1, r2])
        meeting.microphoneEchoes = MicrophoneEchoes(lines: [], speakers: [hiddenR3], restored: false)

        let fresh = SpeakerProfile(label: "Speaker 4", colorHex: "#A855F7")
        let resolved = controller.resolveMicSpeakerLabel(fresh, meeting: meeting)
        #expect(resolved.label == "Room Speaker 4")
    }

    @Test func catchesDuplicatedSeamWordsCutWordFragmentsAndTrailingSingleWordEchoes() {
        let host = SpeakerProfile(label: "Host", colorHex: "#FF5500")
        let room1 = SpeakerProfile(label: "Room Speaker 1", colorHex: "#22C55E")
        let room2 = SpeakerProfile(label: "Room Speaker 2", colorHex: "#2D7FF9")
        func seg(_ sp: SpeakerProfile, _ text: String, _ start: Double, _ end: Double, mic: Bool = false) -> TranscriptSegment {
            TranscriptSegment(speakerId: sp.id, text: text, startTime: start, endTime: end,
                              source: mic ? .localMicrophone : .remoteCall)
        }

        // 1. Duplicated seam words on digital ("street. in the street") must not fool the edit-distance alignment.
        let sys1 = seg(host, "The animal didn't cross the street.", 320.22, 321.98)
        let sys2 = seg(host, "in the street because it was too tired.", 322.06, 324.30)
        let micSpan = seg(room1, "The animal didn't cross the street because it was too", 320.22, 323.18, mic: true)

        // 2. Cut-word suffix fragment ("For it." vs "that came before it.") adjacent to a known echo from the same mic speaker.
        let sysAnchor = seg(host, "And to predict the next token well, the model has to understand everything that", 90.02, 94.98)
        let micAnchor = seg(room1, "And to predict the next token well, the model has to understand everything that", 90.05, 95.10, mic: true)
        let sysBefore = seg(host, "that came before it.", 95.18, 96.38)
        let micCut = seg(room1, "For it.", 95.74, 96.38, mic: true)

        // 3. Trailing single-word echo whose timestamp runs slightly past the digital segment, adjacent to a known echo.
        let sysCalc = seg(host, "What gets corrected are the numbers inside it that decide how every value is calculated.", 434.50, 442.90)
        let micCalcAnchor = seg(room1, "What gets corrected are the numbers inside it that decide how every value is", 434.55, 442.80, mic: true)
        let micCalcTail = seg(room1, "calculated.", 442.86, 443.82, mic: true)

        // 4. An independent speaker repeating a single trailing word WITHOUT adjacent echoes must survive.
        let independentRepeat = seg(room2, "calculated.", 442.86, 443.82, mic: true)

        var meeting = MeetingRecord(
            speakers: [host, room1, room2],
            segments: [sysAnchor, micAnchor, sysBefore, micCut, sys1, micSpan, sys2, sysCalc, micCalcAnchor, micCalcTail, independentRepeat]
                .sorted { $0.startTime < $1.startTime }
        )
        meeting.hidePlaybackEchoes()
        #expect(meeting.segments.map(\.id) == [sysAnchor.id, sysBefore.id, sys1.id, sys2.id, sysCalc.id, independentRepeat.id])
    }
}
