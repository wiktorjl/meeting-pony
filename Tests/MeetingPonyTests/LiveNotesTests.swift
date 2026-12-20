import Foundation
import Testing
@testable import MeetingPony

struct LiveNotesTests {
    let alex = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
    let sam = SpeakerProfile(label: "Sam", colorHex: SpeakerProfile.palette[1])

    func recording(_ lines: [(SpeakerProfile, String)]) -> MeetingRecord {
        MeetingRecord(speakers: [alex, sam], segments: lines.enumerated().map { index, row in
            TranscriptSegment(speakerId: row.0.id, text: row.1, startTime: Double(index * 5), endTime: Double(index * 5 + 4))
        })
    }

    func project(_ meeting: MeetingRecord) -> MeetingNotes {
        MeetingNotes.updating(nil, from: meeting, english: false)
    }

    @Test func catchUpPreservesReportedCauseWithoutInventingAnOwnerOrDecision() async throws {
        let passage = """
        Then, and Putin also said that it's not that we escalate. This is the response of Russia on a new member states that join NATO, Sweden and Finland recently. So putting for some of the reason has just recalled that NATO has expanded before he almost didn't comment the new members of NATO, Finland, and Sweden. So apparently for many years, those countries were not threats for Russia, but now they are. And he portrayed the planned military buildup as a response to Finland and Sweden joining NATO in 2023 and 2024 respectively. And Finland actually has the largest border with Russia. 1340 kilometers. Yeah, this has nothing to do with any aggressive.
        """
        for lines in [[passage], TranscriptText.sentences(passage)] {
            var meeting = recording(lines.map { (alex, $0) })
            meeting.qaHistory = [.init(question: "Catch up", answer: "Putin said Russia owns a new member states.")]
            let report = try await MeetingSummarizer().answer(meeting: meeting, question: "Catch me up")
            #expect(report.text.contains("Putin"))
            #expect(report.text.contains("military buildup as a response to Finland and Sweden joining NATO"))
            #expect(report.text.contains("not threats for Russia, but now"))
            #expect(!report.text.contains("owns"))
            #expect(!report.text.contains("putting for some"))
            #expect(!report.text.contains("a new member states"))
            #expect(!report.text.contains("any aggressive"))
            #expect(!report.text.contains("is speaking"))
            #expect(project(meeting).active(.decision).isEmpty)
            #expect(project(meeting).active(.action).isEmpty)
            #expect(!report.citations.isEmpty)
            #expect(report.citations.allSatisfy { citation in meeting.segments.contains { $0.id == citation.segmentID } })
        }
    }

    @Test func capturesOneCommitmentWithOwnerAndAllItsRevisions() throws {
        let meeting = recording([
            (alex, "Can someone update the release notes?"),
            (sam, "I can take that."),
            (sam, "I will draft the customer release notes and share them in Slack by Thursday morning."),
            (sam, "Actually, make that Friday afternoon."),
            (alex, "I'll draft the release notes instead by noon tomorrow.")
        ])
        let state = project(meeting)
        let action = try #require(state.active(.action).first)
        #expect(state.active(.action).count == 1)
        #expect(action.sourceIDs == meeting.segments.map(\.id))
        #expect(action.owner(in: meeting) == "Alex")
        #expect(action.latest.deadline == "by noon tomorrow")
        #expect(!action.currentText.contains("Thursday"))
        #expect(state.active(.question).isEmpty)
        let report = meeting.report(.actions)
        #expect(!report.text.contains("Sam"))
        #expect(report.citations.count == 5)
    }

    @Test func distinguishesDiscussionFromCommitmentsAndResolvesChanges() throws {
        let meeting = recording([
            (alex, "Could we launch on Tuesday?"),
            (sam, "No, that's just a suggestion."),
            (sam, "I will not send the draft."),
            (alex, "They said we agreed to sign a contract."),
            (sam, "We haven't decided on the launch date."),
            (alex, "We decided to launch on Friday."),
            (sam, "Actually, we agreed to launch on Monday instead."),
            (sam, "I will send the launch plan by Thursday."),
            (sam, "I sent the launch plan."),
            (alex, "I'll prepare the budget on Friday."),
            (alex, "Cancel the budget task."),
            (sam, "Who will review the pricing?"),
            (alex, "Is the server ready?"),
            (sam, "Yes, the server is ready.")
        ])
        let state = project(meeting)
        #expect(state.active(.decision).map(\.text) == [meeting.segments[6].text])
        #expect(state.active(.action).isEmpty)
        #expect(state.active(.proposal).isEmpty)
        #expect(state.active(.question).map(\.text) == ["Who will review the pricing?"])
        #expect(state.items.filter { $0.latest.status == .rejected }.count == 1)
        #expect(state.items.filter { $0.latest.status == .completed }.count == 1)
        #expect(state.items.filter { $0.latest.status == .cancelled }.count == 1)
        #expect(state.items.filter { $0.latest.status == .superseded }.count == 1)
        var prefix = meeting
        var incremental: MeetingNotes?
        prefix.segments = []
        for line in meeting.segments {
            prefix.segments.append(line)
            incremental = MeetingNotes.updating(incremental, from: prefix, english: false)
        }
        #expect(incremental == state)
    }

    @Test func doesNotResolveUnrelatedRequestsOrTreatReportsAsDecisions() {
        let meeting = recording([
            (alex, "Could we raise the budget?"),
            (sam, "We agreed to keep the login page."),
            (sam, "I will complete the migration script by Monday."),
            (alex, "I sent the invitation."),
            (alex, "What are the deployment risks?"),
            (sam, "I will send an invitation."),
            (alex, "If the review is done, I will upload the assets."),
            (sam, "She said, “I'll write the brief.”"),
            (sam, "The team has not decided to ship.")
        ])
        let state = project(meeting)
        #expect(state.active(.decision).count == 1)
        #expect(state.active(.proposal).count == 1)
        #expect(state.active(.question).count == 1)
        #expect(state.active(.action).count == 2)
    }

    @Test func legacyTurnsAndLongRecordingsKeepEvidenceOutsideTheModelWindow() async throws {
        let long = String(repeating: "A background discussion about the color palette. ", count: 190)
        let meeting = recording([(alex, "I will migrate the database by Tuesday. " + long + "We decided to use sapphire."),
                                 (sam, String(repeating: "Unrelated discussion. ", count: 360))])
        let evidence = TranscriptEvidence.all(in: meeting, english: false)
        #expect(TranscriptEvidence.relevant(evidence, question: "Where is sapphire?").contains { $0.sentence.contains("sapphire") })
        let unbroken = String(repeating: "example ", count: 2500) + "terminal"
        let windows = TranscriptEvidence.all(in: recording([(alex, unbroken)]), english: false)
        #expect(windows.map(\.excerpt).joined() == unbroken)
        #expect(TranscriptEvidence.relevant(windows, question: "terminal").contains { $0.excerpt.contains("terminal") })
        let start = Date()
        let report = try await MeetingSummarizer().answer(meeting: meeting, question: "Catch up")
        #expect(report.text.localizedCaseInsensitiveContains("migrate the database"))
        #expect(report.text.contains("use sapphire"))
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func explicitWithdrawalClearsADecisionAndKeepsBothSources() throws {
        let meeting = recording([(alex, "We decided to launch on Friday."),
                                 (sam, "We rescinded that decision."),
                                 (alex, "I can take that.")])
        let state = project(meeting)
        #expect(state.active(.decision).isEmpty)
        #expect(state.active(.action).isEmpty)
        #expect(state.items.first?.latest.status == .cancelled)
        #expect(state.items.first?.sourceIDs == meeting.segments.prefix(2).map(\.id))
    }

    @Test func timingRespectsAbbreviations() {
        let text = "Dr. Nash agrees. Ship it."
        let event = LiveTranscriptionEvent(text: text, startTime: 0, endTime: 3, isFinal: true, confidence: nil,
                                           words: [.init(text: "Dr.", start: 0, end: 0.3),
                                                   .init(text: " Nash agrees.", start: 0.35, end: 1.8),
                                                   .init(text: " Ship it.", start: 2, end: 3)])
        let lines = event.sentences(in: .init(speaker: alex, text: text, startTime: 0, endTime: 3))
        #expect(lines.map(\.text) == ["Dr. Nash agrees.", "Ship it."])
    }

    @Test func timingVocabularyAndLowConfidenceAreSentenceSpecific() throws {
        let text = "Roll out. Fix fig ma."
        let event = LiveTranscriptionEvent(text: text, startTime: 2, endTime: 5, isFinal: true, confidence: 0.9,
                                           words: [.init(text: "Roll out.", start: 2, end: 3, confidence: 1),
                                                   .init(text: " Fix", start: 3.5, end: 4, confidence: 0.99),
                                                   .init(text: " fig ma.", start: 4, end: 5, confidence: 0.2)])
        let lines = event.sentences(in: .init(speaker: alex, text: text, startTime: 2, endTime: 5))
        try #require(lines.count == 2)
        #expect(lines[0].id != lines[1].id && lines[1].continues(lines[0]))
        #expect(lines[0].endTime == 3 && lines[1].startTime == 3.5)
        #expect(!lines[0].needsReview && lines[1].needsReview)
        #expect(lines[1].uncertainWords == ["fig ma."])
        let terms = MeetingVocabulary("fig ma => Figma\nNATO\nAlex\nA+B => $Plan", names: ["Alex", "Sam"])
        #expect(terms.hints == ["Figma", "NATO", "Alex", "$Plan", "Sam"])
        #expect(terms.correcting("Fix Fig Ma. config map A+B.") == "Fix Figma. config map $Plan.")
    }

    @Test func unidentifiedActionsStayUnassignedAfterReopening() throws {
        var unknown = sam
        unknown.isUnidentified = true
        var meeting = recording([(sam, "I will send the invoice by Monday.")])
        meeting.speakers[1] = unknown
        meeting.liveNotes = project(meeting)
        #expect(meeting.liveNotes?.active(.action).first?.owner(in: meeting) == nil)
        let data = try JSONEncoder().encode(meeting)
        let restored = try JSONDecoder().decode(MeetingRecord.self, from: data)
        #expect(restored.liveNotes == meeting.liveNotes)
        #expect(restored.report(.actions).text.contains("Unassigned"))
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func unidentifiedCorrectionsApplyToOneLineOnly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let controller = MeetingController(store: store)
        var meeting = recording([(sam, "I'll share the report."), (sam, "I will check the budget.")])
        meeting.speakers[1].isUnidentified = true
        meeting.speakers[1].label = "Unidentified"
        controller.meetings = [meeting]
        controller.assignUnidentifiedLine(meetingID: meeting.id, segmentID: meeting.segments[0].id, name: "Rae")
        await controller.drainNotes(for: meeting.id)
        let updated = controller.meetings[0]
        let actions = try #require(updated.liveNotes?.active(.action))
        try #require(actions.count == 2)
        #expect(actions[0].owner(in: updated) == "Rae")
        #expect(actions[1].owner(in: updated) == nil)
        #expect(updated.segments[1] == meeting.segments[1])
        #expect(controller.recognition.profiles.isEmpty)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func updatesWhileOpenAndInvalidatesStaleResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let controller = MeetingController(store: store)
        let meeting = recording([(alex, "I will send the invoice by Monday.")])
        let line = meeting.segments[0]
        controller.meetings = [meeting]
        controller.refreshNotes(for: meeting.id)
        controller.reassignSegment(meetingID: meeting.id, segmentID: line.id, newSpeakerID: sam.id)
        controller.correctTranscript(meetingID: meeting.id, segmentID: line.id, replacing: line.text, with: "I will send the invoice by Friday.")
        await controller.drainNotes(for: meeting.id)
        controller.askQuestion(meetingID: meeting.id, question: "Catch up")
        while controller.qaJob.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        let answer = try #require(controller.meetings.first?.qaHistory.last)
        #expect(answer.answer.contains("Sam") && answer.answer.contains("Friday"))
        #expect(answer.citations?.first?.segmentID == line.id)
        controller.askQuestion(meetingID: meeting.id, question: "Where did the invoice go?")
        controller.cancelQuestion()
        #expect(!controller.qaJob.isRunning)
        store.flushNow()
        let reopened = try #require(store.loadAll().first)
        #expect(reopened.liveNotes?.active(.action).first?.owner(in: reopened) == "Sam")
        #expect(reopened.qaHistory.count == 1)
        #expect(reopened.qaHistory.last?.citations == answer.citations)
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func onDeviceQueriesSelectOnlyExistingEvidence() async throws {
        guard MeetingSummarizer.unavailableReason == nil else { return }
        let meeting = recording([(alex, "I will send the invoice by Friday."),
                                 (sam, "The game is on Saturday.")])
        let summarizer = MeetingSummarizer()
        let answer = try await summarizer.answer(meeting: meeting, question: "Who will send the invoice and when?")
        #expect(answer.citations.map(\.segmentID).contains(meeting.segments[0].id))
        #expect(answer.text.contains(meeting.segments[0].text))
        let custom = try await summarizer.digest(meeting: meeting, systemPrompt: "List the commitments.") { _ in }
        #expect(custom.citations.map(\.segmentID).contains(meeting.segments[0].id))
    }

    @Test func anUncertainCorrectionCannotOverrideAClearDeadline() throws {
        var meeting = recording([(alex, "I will send the report by Friday."), (alex, "Actually, make that Monday.")])
        meeting.segments[1].uncertainWords = ["Monday"]
        let pending = meeting.report(.actions)
        #expect(pending.text.contains("Friday"))
        #expect(!pending.text.contains("Monday"))
        #expect(pending.citations.last?.segmentID == meeting.segments[1].id)
        meeting.segments[1].reviewed = true
        let confirmed = meeting.report(.actions)
        #expect(confirmed.text.contains("Monday"))
        #expect(!confirmed.text.contains("Friday"))
    }

    @Test func namedHandoffKeepsOldOwnerInEvidenceOnly() throws {
        let meeting = recording([
            (sam, "Alex will send the release notes by Tuesday."),
            (alex, "Sam will take that instead."),
            (sam, "Actually, make that Wednesday.")
        ])
        let state = project(meeting)
        let action = try #require(state.active(.action).first)
        #expect(state.active(.action).count == 1)
        #expect(action.owner(in: meeting) == "Sam")
        #expect(action.taskText == "Send the release notes")
        #expect(action.latest.deadline == "Wednesday")
        #expect(action.changes.first?.text == meeting.segments[0].text)
        #expect(!meeting.report(.actions).text.contains("Alex"))
    }

    @Test func keepsSeveralDeadlinesAndChangesOnlyTheRequestedTask() throws {
        let meeting = recording([
            (sam, "I am going to send the updated Figma specs to Alex today and then run a regression sweep on Thursday."),
            (sam, "Actually, make that Friday."),
            (sam, "Move it to next Monday."),
            (alex, "When is the release?"),
            (sam, "Wednesday afternoon.")
        ])
        let state = project(meeting)
        let actions = state.active(.action)
        try #require(actions.count == 2)
        #expect(actions[0].latest.deadline == "today")
        #expect(actions[1].latest.deadline == "to next Monday")
        #expect(actions[1].taskText == "Run a regression sweep")
        #expect(!actions[1].currentText.contains("Thursday"))
        #expect(!actions[1].currentText.contains("Friday"))
        #expect(actions[1].owner(in: meeting) == "Sam")
        #expect(state.active(.question).isEmpty)
        #expect(state.items.last { $0.kind == .question }?.latest.status == .answered)
    }

    @Test func proposalRequiresAnExplicitAgreementAndAnAcceptedTaskRetainsItsDueDate() throws {
        let meeting = recording([
            (alex, "Could we bring the rollout forward?"),
            (sam, "Yes."),
            (alex, "Can someone send the release notes by Wednesday?"),
            (sam, "I'll take that.")
        ])
        let state = project(meeting)
        #expect(state.active(.decision).first?.sourceIDs == meeting.segments.prefix(2).map(\.id))
        #expect(state.active(.decision).first?.currentText.contains("Yes.") == true)
        let task = try #require(state.active(.action).first)
        #expect(task.latest.deadline == "by Wednesday")
        #expect(task.taskText == "Send the release notes")
        #expect(task.owner(in: meeting) == "Sam")
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func liveDemoPublishesNotesDuringCaptureAndKeepsEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = MeetingController(store: MeetingStore(directoryURL: directory))
        controller.demoSpeed = 3.0
        controller.playDemoAudioOutLoud = false
        controller.startLiveDemoCall()
        let deadline = Date().addingTimeInterval(80)
        var pending: [UUID: Date] = [:]
        var latencies: [Double] = []
        var sawActionWhileLive = false
        while controller.phase.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard let meeting = controller.selectedMeeting else { continue }
            for line in meeting.segments where pending[line.id] == nil { pending[line.id] = Date() }
            if let notes = meeting.liveNotes {
                if controller.phase.isRecording && !notes.active(.action).isEmpty { sawActionWhileLive = true }
                for line in meeting.segments.prefix(notes.processed) {
                    if let started = pending[line.id], started != .distantPast {
                        latencies.append(Date().timeIntervalSince(started))
                        pending[line.id] = .distantPast
                    }
                }
            }
        }
        #expect(controller.phase == .idle)
        #expect(sawActionWhileLive)
        let maximum = try #require(latencies.max())
        print(String(format: "Live Notes · %d finalized lines, max observed update %.2fs", latencies.count, maximum))
        #expect(maximum < 5)
        let meeting = try #require(controller.selectedMeeting)
        let notes = try #require(meeting.liveNotes)
        #expect(notes.processed == meeting.segments.count)
        #expect(meeting.segments.count >= 12)
        #expect(Set(meeting.speakers.filter { $0.isUnidentified != true }.map(\.id)).count == 3)
        #expect(notes.active(.decision).contains { $0.text.localizedCaseInsensitiveContains("dark mode") })
        let migration = try #require(notes.active(.action).first { $0.text.contains("migration") })
        let release = try #require(notes.active(.action).first { $0.currentText.localizedCaseInsensitiveContains("release notes") })
        #expect(migration.latest.owner != nil && migration.latest.owner == release.latest.owner)
        #expect(migration.latest.deadline?.contains("Wednesday") == true)
        #expect(release.latest.deadline?.contains("Thursday") == true)
        #expect(!meeting.segments.contains { $0.text.isEmpty })
        #expect(notes.items.allSatisfy { note in note.sourceIDs.allSatisfy { id in meeting.segments.contains { $0.id == id } } })
        #expect(meeting.segments.contains { $0.needsReview })
        if controller.parakeetInstalled {
            #expect(meeting.segments.contains { $0.text.contains("Figma") })
            #expect(meeting.segments.contains { $0.text.localizedCaseInsensitiveContains("regression sweep") })
        }
    }
}
