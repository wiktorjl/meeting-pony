import Foundation
import Testing
@testable import MeetingPony

struct RecordingSummaryTests {
    let alex = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
    let sam = SpeakerProfile(label: "Sam", colorHex: SpeakerProfile.palette[1])

    func recording(_ lines: [(SpeakerProfile, String)]) -> MeetingRecord {
        MeetingRecord(speakers: [alex, sam], segments: lines.enumerated().map { index, row in
            TranscriptSegment(speakerId: row.0.id, text: row.1,
                              startTime: Double(index * 5), endTime: Double(index * 5 + 4))
        })
    }

    @Test func deckTabsHaveOneSummaryAndTheUsersOwnNotes() {
        #expect(DeckDetailTab.allCases == [.transcript, .summary, .ask, .notes])
        #expect(DeckDetailTab.allCases.map(\.label) == ["TRANSCRIPT", "SUMMARY", "ASK", "NOTES"])
    }

    @Test func localSummaryExtractsFocusPurposeTopicsAndGroundedKeyPoints() throws {
        let meeting = recording([
            (alex, "Good morning everyone, thanks for joining the Q4 mobile launch sync."),
            (alex, "Let us quickly review our rollout readiness and lock in our final action items before Friday."),
            (sam, "On the backend side, the new billing webhook pipeline passed load testing yesterday."),
            (sam, "I will finish the database migration script and deploy it to staging by Wednesday afternoon."),
            (alex, "From design and QA, we found one layout bug on the iPad checkout screen."),
            (alex, "We also decided to postpone the dark mode analytics chart until version two point one so we do not risk the Monday launch date.")
        ])
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let input = SummaryInput(meeting: meeting, notes: notes)
        let summary = input.local

        #expect(!summary.focus.isEmpty)
        #expect(summary.purpose?.contains("rollout readiness") == true)
        #expect(summary.topics.count >= 2)
        #expect(summary.processed == meeting.segments.count)
        #expect(summary.lastID == meeting.segments.last?.id)
        #expect(summary.isValid(for: meeting.segments))

        let allPoints = summary.topics.flatMap(\.points)
        #expect(allPoints.contains { $0.text.contains("billing webhook pipeline") })
        #expect(allPoints.contains { $0.text.contains("iPad checkout screen") })
        #expect(allPoints.contains { $0.text.contains("dark mode analytics chart") })
        #expect(allPoints.allSatisfy { !$0.sources.isEmpty })

        let report = summary.report(in: meeting)
        #expect(report.text.contains("**Focus**"))
        #expect(report.text.contains("**Purpose**"))
        #expect(!report.citations.isEmpty)
    }

    @Test func uncertainLinesStayOutOfSummaryAndInvalidCachedSummaryIsRejected() throws {
        var meeting = recording([
            (alex, "Our goal is to stabilize the payment retry worker."),
            (sam, "The retry worker uses exponential backoff because downstream timeouts spike at noon."),
            (sam, "We should drop the queue limit to five.")
        ])
        meeting.segments[2].uncertainWords = ["five"]

        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let summary = SummaryInput(meeting: meeting, notes: notes).local
        let texts = summary.topics.flatMap(\.points).map(\.text)

        #expect(texts.contains { $0.contains("exponential backoff") })
        #expect(!texts.contains { $0.contains("queue limit") })
        #expect(summary.isValid(for: meeting.segments))

        // Persistence keeps a valid topic summary and drops one referencing unconfirmed or stale segments.
        meeting.topicSummary = summary
        let encoded = try JSONEncoder().encode(meeting)
        let decoded = try JSONDecoder().decode(MeetingRecord.self, from: encoded)
        #expect(decoded.topicSummary == summary)

        var stale = meeting
        stale.segments[1].uncertainWords = ["backoff"]
        let staleDecoded = try JSONDecoder().decode(MeetingRecord.self, from: try JSONEncoder().encode(stale))
        #expect(staleDecoded.topicSummary == nil)
    }

    @Test func organizedOutlineDeduplicatesAndFallsBackToLocalPurpose() throws {
        let meeting = recording([
            (alex, "Let's review the caching architecture for the search service."),
            (sam, "Redis handles hot queries because p99 latency drops below ten milliseconds."),
            (alex, "On the indexing side, nightly snapshots rebuild the inverted index in four minutes.")
        ])
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let input = SummaryInput(meeting: meeting, notes: notes)
        try #require(input.evidence.count >= 2)

        #expect(input.organized(focus: "   ", purpose: "", groups: [("Caching", [1])]) == nil)
        #expect(input.organized(focus: "Search", purpose: "", groups: [("Bad", [0, 99])]) == nil)

        let organized = try #require(input.organized(
            focus: "Search service caching and indexing",
            purpose: "  ",
            groups: [
                ("Hot query caching", [1, 1, 99]),
                ("Nightly indexing", [1, 2])
            ]
        ))
        #expect(organized.focus == "Search service caching and indexing")
        #expect(organized.purpose == input.local.purpose)
        #expect(organized.topics.count == 2)
        #expect(organized.topics[0].points == [input.evidence[0]])
        #expect(organized.topics[1].points == [input.evidence[1]])
    }

    @Test func exportMarkdownUsesTopicSummaryAndPreservesLegacyHeadingWhenEmpty() {
        var meeting = recording([
            (alex, "Let us discuss the release checklist for Friday."),
            (sam, "Staging verification passed all payment integration tests.")
        ])
        let legacy = MeetingSummary(text: "Legacy summary body.", templateName: "Executive brief", systemPrompt: "")
        meeting.summary = legacy

        // Empty topicSummary should not demote the legacy summary heading.
        meeting.topicSummary = RecordingSummary(focus: "", purpose: nil, topics: [],
                                                processed: meeting.segments.count, lastID: meeting.segments.last?.id)
        let withEmptyTopic = meeting.exportMarkdown()
        #expect(withEmptyTopic.contains("## Summary\n\nLegacy summary body."))
        #expect(!withEmptyTopic.contains("## Previously saved summary"))

        // Non-empty topicSummary becomes ## Summary and keeps legacy summary under Previously saved summary.
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        meeting.topicSummary = SummaryInput(meeting: meeting, notes: notes).local
        let withTopic = meeting.exportMarkdown()
        #expect(withTopic.contains("## Summary\n\n**Focus**"))
        #expect(withTopic.contains("## Previously saved summary\n\nLegacy summary body."))
    }

    @MainActor
    @Test func summaryClockRefreshesAutomaticallyDuringRecordingAndInvalidatesOnEdit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = MeetingController(store: MeetingStore(directoryURL: directory))

        #expect(controller.summaryRefreshInterval == .seconds(5))
        controller.summaryRefreshInterval = .milliseconds(80)
        controller.useOnDeviceSummaryModel = false

        let meeting = recording([
            (alex, "Let us review the Q4 infrastructure migration plan."),
            (sam, "The database replica passed failover testing yesterday.")
        ])
        controller.meetings = [meeting]
        controller.selectedMeetingID = meeting.id
        controller.activeMeetingID = meeting.id
        controller.phase = .recording(.liveCall)

        // Wait for the periodic clock to publish the initial summary automatically.
        let firstDeadline = Date().addingTimeInterval(2)
        while controller.meetings[0].topicSummary == nil && Date() < firstDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let first = try #require(controller.meetings[0].topicSummary)
        #expect(first.processed == 2)
        #expect(first.purpose?.contains("infrastructure migration") == true)

        // Add another sentence while recording; the next clock tick updates the summary.
        let third = TranscriptSegment(speakerId: alex.id,
                                      text: "On the networking side, load balancer health checks now run every two seconds.",
                                      startTime: 10, endTime: 14)
        controller.meetings[0].segments.append(third)
        let secondDeadline = Date().addingTimeInterval(2)
        while (controller.meetings[0].topicSummary?.processed ?? 0) < 3 && Date() < secondDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let second = try #require(controller.meetings[0].topicSummary)
        #expect(second.processed == 3)
        #expect(second.topics.flatMap(\.points).contains { $0.text.contains("health checks") })

        // Pausing flushes any new segment without waiting for another tick.
        let fourth = TranscriptSegment(speakerId: sam.id,
                                       text: "We decided to freeze schema changes until Monday.",
                                       startTime: 15, endTime: 19)
        controller.meetings[0].segments.append(fourth)
        controller.phase = .paused(.liveCall)
        await controller.drainSummary(for: meeting.id)
        #expect(controller.meetings[0].topicSummary?.processed == 4)

        // Stop recording and verify editing a transcript line invalidates and refreshes the summary.
        controller.activeMeetingID = nil
        controller.phase = .idle
        controller.correctTranscript(
            meetingID: meeting.id,
            segmentID: fourth.id,
            replacing: fourth.text,
            with: "We decided to freeze schema changes until Tuesday."
        )
        await controller.drainNotes(for: meeting.id)
        await controller.drainSummary(for: meeting.id)
        let updated = try #require(controller.meetings[0].topicSummary)
        #expect(updated.topics.flatMap(\.points).contains { $0.text.contains("Tuesday") })
        #expect(!updated.topics.flatMap(\.points).contains { $0.text.contains("Monday") })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func onDeviceSummaryOrganizesFocusPurposeAndTopicsFromEvidence() async throws {
        guard MeetingSummarizer.unavailableReason == nil else { return }
        let meeting = recording([
            (alex, "Good morning everyone, thanks for joining the Q4 mobile launch sync."),
            (alex, "Let us quickly review our rollout readiness and lock in our final action items before Friday."),
            (sam, "On the backend side, the new billing webhook pipeline passed load testing yesterday."),
            (sam, "I will finish the database migration script and deploy it to staging by Wednesday afternoon."),
            (alex, "From design and QA, we found one layout bug on the iPad checkout screen."),
            (alex, "We also decided to postpone the dark mode analytics chart until version two point one so we do not risk the Monday launch date.")
        ])
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let input = SummaryInput(meeting: meeting, notes: notes)
        let refined = try #require(try await input.organizedOnDevice())
        #expect(!refined.focus.isEmpty)
        #expect(refined.purpose?.isEmpty == false)
        #expect(!refined.topics.isEmpty)
        #expect(refined.isValid(for: meeting.segments))
    }
}
