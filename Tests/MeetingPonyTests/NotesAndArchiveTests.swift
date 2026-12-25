import Foundation
import Testing
@testable import MeetingPony

struct NotesAndArchiveTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        c.firstWeekday = 2
        return c
    }()

    private func day(_ text: String) -> Date { ISO8601DateFormatter().date(from: text + "T12:00:00Z")! }

    private func meeting(_ title: String, on date: Date, _ lines: [(String, String)], notes: [UserNote] = []) -> MeetingRecord {
        var speakers: [SpeakerProfile] = []
        let segments = lines.enumerated().map { i, line -> TranscriptSegment in
            if !speakers.contains(where: { $0.label == line.0 }) { speakers.append(SpeakerProfile(label: line.0, colorHex: "#FF5500")) }
            let id = speakers.first { $0.label == line.0 }!.id
            return TranscriptSegment(speakerId: id, text: line.1, startTime: Double(i) * 10, endTime: Double(i) * 10 + 8)
        }
        var record = MeetingRecord(title: title, createdAt: date, endedAt: date, durationSeconds: Double(lines.count) * 10,
                                   speakers: speakers, segments: segments)
        record.userNotes = UserNote.ordered(notes)
        return record
    }

    private func query(_ text: String, now: String = "2026-12-16", speakers: Set<String> = ["Daniel Smith", "Daniel Kowalski", "Will Jones", "Ana", "Speaker 2"]) -> ArchiveQuery {
        ArchiveQuery(text, speakers: speakers, now: day(now), calendar: calendar)
    }

    // MARK: Own notes

    @Test func notesAreSavedSearchableAndProtectedFromOlderVersions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(directoryURL: root)
        let plain = meeting("Plain", on: day("2026-12-01"), [("Ana", "Hello.")])
        let noted = meeting("Noted", on: day("2026-12-02"), [("Ana", "Hello.")],
                            notes: [UserNote(text: "Later", time: 20), UserNote(text: "General"), UserNote(text: "Early\n![x](http://a)", time: 5)])
        store.save(plain)
        store.save(noted)
        #expect(store.flushNow().isEmpty)
        let loaded = store.loadAll()
        let reloaded = try #require(loaded.first { $0.id == noted.id })
        #expect(reloaded.userNotes.map(\.text) == ["Early\n![x](http://a)", "Later", "General"])
        // Version 2 apps would drop notes, so only that meeting is closed to them.
        #expect(reloaded.schemaVersion == 3 && loaded.first { $0.id == plain.id }?.schemaVersion == 2)

        let markdown = reloaded.exportMarkdown()
        #expect(markdown.contains("## My notes\n\n- **[00:05]** Early\n  !\\[x]\\(http://a)\n- **[00:20]** Later\n- General\n"))
        #expect(!plain.exportMarkdown().contains("My notes"))
    }

    @MainActor @Test func noteEditsCanBeUndone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = MeetingController(store: MeetingStore(directoryURL: root))
        controller.useOnDeviceSummaryModel = false
        let record = meeting("Call", on: Date(), [("Ana", "Hello.")])
        controller.meetings = [record]
        let undo = UndoManager()
        undo.groupsByEvent = false
        func step(_ body: () -> Void) { undo.beginUndoGrouping(); body(); undo.endUndoGrouping() }
        func texts() -> [String] { controller.meetings[0].userNotes.map(\.text) }

        step { controller.addNote("  Ask about pricing \n", to: record.id, at: 12, undoManager: undo) }
        controller.addNote("   ", to: record.id, at: 3)
        #expect(texts() == ["Ask about pricing"] && controller.meetings[0].userNotes[0].time == 12)
        let id = controller.meetings[0].userNotes[0].id
        step { controller.updateNote(id, in: record.id, text: "Ask about renewal", undoManager: undo) }
        step { controller.updateNote(id, in: record.id, text: "", undoManager: undo) }
        #expect(texts().isEmpty)
        undo.undo()
        #expect(texts() == ["Ask about renewal"])
        undo.undo()
        #expect(texts() == ["Ask about pricing"])
        undo.redo()
        #expect(texts() == ["Ask about renewal"])
    }

    // MARK: Templates

    @Test func everyTemplateHasAReportAndTheEmailLeavesOutTimesAndPersonalNotes() throws {
        let record = meeting("Launch", on: day("2026-12-02"), [
            ("Ana", "We decided to launch the pricing page in January."),
            ("Will Jones", "I will update the release notes by Thursday.")
        ], notes: [UserNote(text: "Ana sounded unsure", time: 3)])
        for template in SummaryTemplate.all {
            let report = try #require(record.report(template))
            #expect(report.text.contains("release notes"), "\(template.name)")
            #expect(report.text.contains("Ana sounded unsure") == ["notes", "minutes"].contains(template.id), "\(template.name)")
        }
        let email = try #require(SummaryTemplate.all.first { $0.id == "email" })
        let text = email.copyText(try #require(record.report(email)))
        #expect(!text.contains("##") && !text.contains("[00:") && text.contains("Action items:\n- Will Jones"))
    }

    // MARK: Reading a question

    @Test func periodsAreReadFromQuestions() {
        // Wednesday 16 December 2026.
        #expect(query("What did we decide last week?").contains(day("2026-12-09")))
        #expect(!query("What did we decide last week?").contains(day("2026-12-14")))
        #expect(query("What came up this month?").contains(day("2026-12-01")))
        #expect(!query("What came up this month?").contains(day("2026-11-30")))
        #expect(query("pricing in the last 3 days").contains(day("2026-12-13")))
        #expect(!query("pricing in the last 3 days").contains(day("2026-12-12")))
        #expect(query("What happened yesterday?").dates?.duration == 86_400)
        // A month without a year is the most recent one.
        #expect(query("decisions in November", now: "2027-01-05").contains(day("2026-11-20")))
        #expect(query("decisions since November 2025").contains(day("2026-02-01")))
        // Deadlines and the modal verb "may" aren't periods.
        #expect(query("What is due this week?").dates == nil)
        #expect(query("What must be done by this month?").dates == nil)
        #expect(query("What may change?").dates == nil)
    }

    @Test func peopleAndTopicsAreReadFromQuestions() {
        let promised = query("What has Daniel promised this month?")
        #expect(promised.kind == .action && promised.topic.isEmpty)
        #expect(promised.people == ["daniel smith", "daniel kowalski"])
        #expect(query("Daniel Smith's action items").people == ["daniel smith"])
        #expect(query("What will Ana do?").people == ["ana"])
        #expect(query("What did Will promise?").people == ["will jones"])
        #expect(query("Will we ship?").people.isEmpty)
        #expect(query("What did speaker 2 say?").people.isEmpty)
        let pricing = query("What decisions were made about the pricing page last week?")
        #expect(pricing.kind == .decision && pricing.topic == ["pric", "page"])
        #expect(query("Why did we decide to delay?").kind == nil)
        #expect(query("What did Ana say about hiring?").kind == nil)
    }

    // MARK: Answers

    private var archive: [MeetingRecord] {
        [
            meeting("Weekly sync", on: day("2026-12-15"), [
                ("Daniel Smith", "I will send the contract to legal by Friday."),
                ("Ana", "I will update the pricing page tomorrow.")
            ]),
            meeting("Budget review", on: day("2026-12-03"), [
                ("Daniel Smith", "I will prepare the budget spreadsheet."),
                ("Ana", "We decided to delay the hiring plan.")
            ], notes: [UserNote(text: "Kestrel vendor seems overpriced")]),
            meeting("Kickoff", on: day("2026-10-01"), [("Daniel Smith", "I will book the venue.")])
        ]
    }

    @Test func commitmentsAcrossMeetingsNeedNoModel() async throws {
        let answer = try await MeetingSummarizer().answer(archive: archive, question: "What has Daniel promised this month?", now: day("2026-12-16"))
        #expect(answer.groups.map(\.title) == ["Weekly sync", "Budget review"])
        #expect(answer.text.contains("contract") && answer.text.contains("budget spreadsheet"))
        #expect(!answer.text.contains("pricing page") && !answer.text.contains("venue"))
        #expect(answer.scope == "Action items · Daniel Smith · this month · 2 calls")
        let source = try #require(answer.groups.first?.lines.first)
        #expect(archive[0].segments.first?.text.contains("contract") == true && source.time == "00:00")

        let topic = try await MeetingSummarizer().answer(archive: archive, question: "Any action items about pricing?", now: day("2026-12-16"))
        #expect(topic.groups.map(\.title) == ["Weekly sync"] && topic.groups[0].lines.count == 1)

        let none = try await MeetingSummarizer().answer(archive: archive, question: "What decisions were made in November?", now: day("2026-12-16"))
        #expect(none.groups.isEmpty && none.message?.contains("no calls from this period") == true)
    }

    @Test func candidatesRankTheRightMeetingAndIncludeOwnNotes() async throws {
        let q = query("Which vendor was Kestrel?", speakers: [])
        let found = await ArchiveSearch.candidates(q, in: archive, english: false)
        #expect(found.first?.title == "Budget review" && found.first?.row.note != nil)
        #expect(ArchiveSearch.groups([found[0]])[0].lines[0].time == "NOTE")
        let byTitle = await ArchiveSearch.candidates(query("What happened in the kickoff?", speakers: []), in: archive, english: false)
        #expect(byTitle.first?.title == "Kickoff")
    }

    @Test func longListsAndRequestsAreBounded() async {
        let many = (0..<40).map { i in
            meeting("Call \(i)", on: day("2026-12-01").addingTimeInterval(Double(i) * 3_600),
                    [("Ana", "I will review the \(i) launch plan."), ("Daniel Smith", "I will draft the \(i) launch budget.")])
        }
        let items = await ArchiveSearch.items(query("List action items"), in: many)
        let (groups, message) = ArchiveSearch.limited(items)
        #expect(groups.reduce(0) { $0 + $1.lines.count } == 60 && groups.first?.title == "Call 39")
        #expect(message?.contains("60 of 80") == true)

        let long = String(repeating: "launch details matter here ", count: 18)
        let wordy = many.map { meeting($0.title, on: $0.createdAt, (0..<12).map { ("Ana", "\(long)\($0).") }) }
        let windows = ArchiveSearch.windows(await ArchiveSearch.candidates(query("launch details"), in: wordy, english: false))
        #expect(windows.count == ArchiveSearch.maxWindows)
        #expect(windows.allSatisfy { $0.reduce(0) { $0 + ArchiveSearch.prompt($1).utf8.count + 10 } <= ArchiveSearch.windowBytes })
    }

    @MainActor @Test func deletingAMeetingRemovesItsQuotesFromAnswers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = MeetingController(store: MeetingStore(directoryURL: root))
        controller.useOnDeviceSummaryModel = false
        controller.meetings = archive
        controller.askArchive("List every action item")
        let deadline = Date().addingTimeInterval(10)
        while controller.archiveQA.isRunning && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(controller.archiveQA.answers.first?.groups.count == 3)
        _ = controller.deleteMeetings(ids: [controller.meetings[0].id])
        #expect(controller.archiveQA.answers.first?.groups.map(\.title) == ["Budget review", "Kickoff"])
        _ = controller.deleteMeetings(ids: Set(controller.meetings.map(\.id)))
        #expect(controller.archiveQA.answers.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1" && MeetingSummarizer.unavailableReason == nil))
    func freeFormQuestionsAcrossMeetingsQuoteTheRightCall() async throws {
        let answer = try await MeetingSummarizer().answer(archive: archive, question: "What happened to the hiring plan?", now: day("2026-12-16"))
        #expect(answer.groups.map(\.title) == ["Budget review"] && answer.text.contains("delay the hiring plan"))
        let missing = try await MeetingSummarizer().answer(archive: archive, question: "Who won the football match?", now: day("2026-12-16"))
        #expect(missing.groups.isEmpty)
    }
}
