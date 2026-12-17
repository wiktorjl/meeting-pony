import Foundation
import Testing
@testable import MeetingPony

struct OutputSafetyTests {
    @Test func summaryGeneratedBeforeAnEditIsFlagged() throws {
        let generated = Date(timeIntervalSince1970: 1_000)
        var meeting = MeetingRecord(title: "Sync", summary: MeetingSummary(
            text: "Summary", templateName: "Executive brief", systemPrompt: "", generatedAt: generated))
        #expect(!meeting.summaryPredatesEdits)
        meeting.editedAt = generated.addingTimeInterval(-60)
        #expect(!meeting.summaryPredatesEdits)
        meeting.editedAt = generated.addingTimeInterval(60)
        #expect(meeting.summaryPredatesEdits)
        #expect(meeting.exportMarkdown().contains("Generated before the transcript was last edited"))

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reloaded = try decoder.decode(MeetingRecord.self, from: encoder.encode(meeting))
        #expect(reloaded.editedAt == meeting.editedAt && reloaded.summaryPredatesEdits)
    }
}
