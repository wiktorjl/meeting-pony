import Foundation
import Testing
@testable import MeetingPony

struct MeetingStoreTests {
    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func setMode(_ mode: Int, of folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
    }

    @Test func deleteWaitsForAnInProgressSaveSoTheMeetingCannotReturn() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let speaker = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
        let lines = (0..<300).map {
            TranscriptSegment(speakerId: speaker.id, text: "Line \($0) of a long meeting.", startTime: Double($0), endTime: Double($0) + 1)
        }
        let meetings = (1...40).map { MeetingRecord(title: "Meeting \($0)", speakers: [speaker], segments: lines) }
        meetings.forEach(store.save)
        store.flushNow()
        for var meeting in meetings {
            meeting.title += " (edited)"
            store.save(meeting)
        }

        // Delete while a background save is writing the edited versions.
        let flushed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            store.flushNow()
            flushed.signal()
        }
        let deadline = Date().addingTimeInterval(5)
        var writing = false
        while !writing && Date() < deadline {
            writing = meetings.contains { meeting in
                let file = directory.appendingPathComponent("\(meeting.id.uuidString).json")
                return (try? String(contentsOf: file, encoding: .utf8))?.contains("(edited)") == true
            }
        }
        for meeting in meetings { try store.delete(id: meeting.id) }
        flushed.wait()
        store.flushNow()
        #expect(store.loadAll().isEmpty)
    }

    @Test func deletingAMeetingBeforeItsFirstSaveLeavesNothing() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let meeting = MeetingRecord(title: "Draft")
        store.save(meeting)
        try store.delete(id: meeting.id)
        store.flushNow()
        #expect(store.loadAll().isEmpty)
    }

    @Test func failedDeleteThrowsAndTheMeetingStaysSaved() throws {
        let directory = temporaryFolder()
        let store = MeetingStore(directoryURL: directory)
        defer {
            try? setMode(0o700, of: directory)
            try? FileManager.default.removeItem(at: directory)
        }
        let meeting = MeetingRecord(title: "Budget")
        store.save(meeting)
        store.flushNow()
        try setMode(0o500, of: directory)
        #expect(throws: (any Error).self) { try store.delete(id: meeting.id) }
        try setMode(0o700, of: directory)
        #expect(store.loadAll().map(\.id) == [meeting.id])
    }

    @MainActor
    @Test func failedBackgroundSaveIsReported() async throws {
        @MainActor final class Reports { var messages: [String] = [] }
        let directory = temporaryFolder()
        let store = MeetingStore(directoryURL: directory)
        defer {
            try? setMode(0o700, of: directory)
            try? FileManager.default.removeItem(at: directory)
        }
        let reports = Reports()
        store.onWriteFailure { reports.messages.append($0) }
        try setMode(0o500, of: directory)
        store.save(MeetingRecord(title: "Standup"))
        store.flushNow()
        for _ in 0..<100 where reports.messages.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reports.messages.count == 1)
        #expect(reports.messages.first?.contains("Couldn’t save “Standup”") == true)
    }

    @Test func storeFoldersAreOwnerOnlyIncludingExistingOnes() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        _ = MeetingStore(directoryURL: directory)
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }
}
