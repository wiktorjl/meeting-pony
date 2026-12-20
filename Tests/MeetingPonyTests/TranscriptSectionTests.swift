import Foundation
import Testing
@testable import MeetingPony

struct TranscriptSectionTests {
    private final class StubTap: SystemAudioTapping, MicrophoneCapturing {
        func requestPermission() async -> Bool { false }
        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {}
        func stop() {}
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        utcCalendar().date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test func groupsTranscriptsIntoExpectedDateSectionsAtDayBoundaries() {
        let calendar = utcCalendar()
        let now = date(2026, 6, 30, 15, 30)

        let todayLate = MeetingRecord(title: "Today late", createdAt: date(2026, 6, 30, 14, 0))
        let todayStart = MeetingRecord(title: "Today midnight", createdAt: date(2026, 6, 30, 0, 0))
        let yesterdayEnd = MeetingRecord(title: "Yesterday late", createdAt: date(2026, 6, 29, 23, 59))
        let yesterdayStart = MeetingRecord(title: "Yesterday midnight", createdAt: date(2026, 6, 29, 0, 0))
        let twoDaysAgo = MeetingRecord(title: "2 days ago", createdAt: date(2026, 6, 28, 23, 59))
        let sevenDaysAgo = MeetingRecord(title: "7 days ago", createdAt: date(2026, 6, 23, 0, 0))
        let eightDaysAgo = MeetingRecord(title: "8 days ago", createdAt: date(2026, 6, 22, 23, 59))
        let thirtyDaysAgo = MeetingRecord(title: "30 days ago", createdAt: date(2026, 5, 31, 0, 0))
        let thirtyOneDaysAgo = MeetingRecord(title: "31 days ago", createdAt: date(2026, 5, 30, 23, 59))
        let lastYear = MeetingRecord(title: "Last year", createdAt: date(2025, 1, 10, 9, 0))

        let input = [
            todayLate, todayStart,
            yesterdayEnd, yesterdayStart,
            twoDaysAgo, sevenDaysAgo,
            eightDaysAgo, thirtyDaysAgo,
            thirtyOneDaysAgo, lastYear
        ]

        let sections = MeetingDateSection.group(input, activeID: nil, now: now, calendar: calendar)
        #expect(sections.map(\.id) == [.today, .yesterday, .pastWeek, .pastMonth, .older])
        #expect(sections.map(\.title) == ["Today", "Yesterday", "Past Week", "Past Month", "Older"])
        #expect(sections[0].meetings.map(\.id) == [todayLate.id, todayStart.id])
        #expect(sections[1].meetings.map(\.id) == [yesterdayEnd.id, yesterdayStart.id])
        #expect(sections[2].meetings.map(\.id) == [twoDaysAgo.id, sevenDaysAgo.id])
        #expect(sections[3].meetings.map(\.id) == [eightDaysAgo.id, thirtyDaysAgo.id])
        #expect(sections[4].meetings.map(\.id) == [thirtyOneDaysAgo.id, lastYear.id])
    }

    @Test func activeRecordingStaysInActiveSectionAndEmptySectionsAreOmitted() {
        let calendar = utcCalendar()
        let now = date(2026, 6, 30, 15, 30)
        let active = MeetingRecord(title: "Overnight call", createdAt: date(2026, 6, 29, 23, 0))
        let older = MeetingRecord(title: "Archive", createdAt: date(2025, 12, 1, 10, 0))

        let live = MeetingDateSection.group([active, older], activeID: active.id, paused: false, now: now, calendar: calendar)
        #expect(live.map(\.id) == [.active, .older])
        #expect(live.map(\.title) == ["Live Now", "Older"])
        #expect(live[0].meetings.map(\.id) == [active.id])

        let paused = MeetingDateSection.group([active, older], activeID: active.id, paused: true, now: now, calendar: calendar)
        #expect(paused.map(\.id) == [.active, .older])
        #expect(paused.map(\.title) == ["Paused", "Older"])

        let saving = MeetingDateSection.group([active, older], activeID: active.id, activeTitle: "Saving", now: now, calendar: calendar)
        #expect(saving.map(\.id) == [.active, .older])
        #expect(saving.map(\.title) == ["Saving", "Older"])
    }

    @MainActor
    @Test func bulkRemoveAndUndoKeepSelectionAndDiskInSync() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)

        let m1 = MeetingRecord(title: "Today call", createdAt: date(2026, 6, 30, 11, 0))
        let m2 = MeetingRecord(title: "Yesterday A", createdAt: date(2026, 6, 29, 16, 0))
        let m3 = MeetingRecord(title: "Yesterday B", createdAt: date(2026, 6, 29, 10, 0))
        let m4 = MeetingRecord(title: "Older call", createdAt: date(2026, 5, 1, 9, 0))
        for m in [m1, m2, m3, m4] { store.save(m) }
        store.flushNow()

        let controller = MeetingController(store: store, systemTap: StubTap(), microphone: StubTap())
        controller.selectedMeetingID = m2.id

        // Remove the "Yesterday" section (m2 and m3).
        let removedSection = controller.deleteMeetings(ids: [m2.id, m3.id])
        #expect(removedSection.map(\.id) == [m2.id, m3.id])
        #expect(controller.meetings.map(\.id) == [m1.id, m4.id])
        #expect(controller.selectedMeetingID == m4.id)
        #expect(store.loadAll().map(\.id) == [m1.id, m4.id])

        // Undo restores both records, original selection, and disk persistence.
        controller.restoreMeetings(removedSection, selecting: m2.id)
        store.flushNow()
        #expect(controller.meetings.map(\.id) == [m1.id, m2.id, m3.id, m4.id])
        #expect(controller.selectedMeetingID == m2.id)
        #expect(store.loadAll().map(\.id) == [m1.id, m2.id, m3.id, m4.id])

        // Remove all saved transcripts.
        let removedAll = controller.deleteMeetings(ids: Set(controller.meetings.map(\.id)))
        #expect(removedAll.count == 4)
        #expect(controller.meetings.isEmpty)
        #expect(controller.selectedMeetingID == nil)
        #expect(store.loadAll().isEmpty)

        // Undo restores all four and selects the previously selected one.
        controller.restoreMeetings(removedAll, selecting: m2.id)
        store.flushNow()
        #expect(controller.meetings.map(\.id) == [m1.id, m2.id, m3.id, m4.id])
        #expect(controller.selectedMeetingID == m2.id)
        #expect(store.loadAll().count == 4)
    }

    @MainActor
    @Test func partialDeleteFailureKeepsLockedTranscriptAndReportsError() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = MeetingStore(directoryURL: directory)

        let removable = MeetingRecord(title: "Removable call", createdAt: date(2026, 6, 30, 11, 0))
        let locked = MeetingRecord(title: "Locked call", createdAt: date(2026, 6, 29, 11, 0))
        let lockedURL = directory.appendingPathComponent("\(locked.id.uuidString).json")
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: lockedURL.path)
            try? FileManager.default.removeItem(at: directory)
        }

        store.save(removable)
        store.save(locked)
        store.flushNow()

        let controller = MeetingController(store: store, systemTap: StubTap(), microphone: StubTap())
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: lockedURL.path)

        let removed = controller.deleteMeetings(ids: [removable.id, locked.id])
        #expect(removed.map(\.id) == [removable.id])
        #expect(controller.meetings.map(\.id) == [locked.id])
        #expect(store.loadAll().map(\.id) == [locked.id])
        #expect(controller.errorBanner?.contains("Couldn’t delete “Locked call”") == true)

        // Restoring only returns what was actually removed without duplicating the kept record.
        controller.restoreMeetings(removed, selecting: removable.id)
        store.flushNow()
        #expect(controller.meetings.map(\.id) == [removable.id, locked.id])
        #expect(store.loadAll().map(\.id) == [removable.id, locked.id])
    }
}
