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

struct ModelPinTests {
    @Test func missingOrTamperedModelFilesAreRejected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(SpeakerActivityModelPin.problem(in: directory)?.hasSuffix("is missing") == true)
        for path in SpeakerActivityModelPin.files.keys {
            let file = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("tampered".utf8).write(to: file)
        }
        #expect(SpeakerActivityModelPin.problem(in: directory)?.hasSuffix("doesn't match the pinned model") == true)
        #expect(SpeakerActivityModelPin.revision.count == 40)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func cachedModelMatchesThePin() {
        #expect(SpeakerActivityModelPin.problem() == nil)
    }
}
