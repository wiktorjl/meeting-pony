import Foundation
import Testing
@testable import MeetingPony

/// The file rules, without a controller.
struct FolderExporterTests {
    private final class Sandbox {
        let root: URL
        let folder: URL
        var exporter: FolderExporter
        var revision = 0

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("FolderExporter-\(UUID().uuidString)", isDirectory: true)
            folder = root.appendingPathComponent("Vault", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            exporter = FolderExporter(rootDirectoryURL: root)
            exporter.turnOn()
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// As after a quit: only what was written to disk is known.
        func relaunch() {
            _ = exporter.finish(timeout: 5)
            exporter = FolderExporter(rootDirectoryURL: root)
            exporter.turnOn()
        }

        func export(_ id: UUID, title: String = "Planning", _ markdown: String, to other: URL? = nil) throws -> FolderExporter.Outcome {
            exporter.expect(id)
            guard exporter.markChanged(id, hasContent: true) else { return .skipped }
            let target = other ?? folder
            return try exporter.export(ExportSnapshot(id: id, date: FolderExporterTests.date, title: title, markdown: markdown,
                                                      revision: exporter.pending[id] ?? 0), to: target, folderID: target.path)
        }

        var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
        func read(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
        func write(_ text: String, _ name: String) throws {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
    }

    static let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 9, minute: 5))!
    private let name = "2026-03-04 0905 Planning.md"

    @Test func writesThenUpdatesTheSameFile() throws {
        let box = try Sandbox(), id = UUID()
        #expect(try box.export(id, "one") == .written(name))
        #expect(try box.export(id, "one") == .unchanged)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_000_000)],
                                              ofItemAtPath: box.folder.appendingPathComponent(name).path)
        box.relaunch()
        #expect(try box.export(id, "two") == .written(name))
        #expect(box.files == [name])
        #expect(try box.read(name) == "two")
        let created = try FileManager.default.attributesOfItem(atPath: box.folder.appendingPathComponent(name).path)[.creationDate] as? Date
        #expect(created == Date(timeIntervalSince1970: 1_000_000))
        #expect(box.exporter.pending.isEmpty)
    }

    @Test func aFileTheUserEditedIsNeverTouchedAgain() throws {
        let box = try Sandbox(), id = UUID()
        _ = try box.export(id, "one")
        try box.write("one, with my own thoughts", name)
        #expect(try box.export(id, title: "Renamed", "two") == .leftAlone)
        box.relaunch()
        // Not even when the user's text happens to be put back.
        try box.write("one", name)
        #expect(try box.export(id, "three") == .skipped)
        #expect(box.files == [name])
        #expect(try box.read(name) == "one")
    }

    @Test func aFileTheUserDeletedOrMovedIsNotRecreated() throws {
        let box = try Sandbox(), id = UUID()
        _ = try box.export(id, "one")
        try FileManager.default.removeItem(at: box.folder.appendingPathComponent(name))
        #expect(try box.export(id, "two") == .leftAlone)
        #expect(try box.export(id, "three") == .skipped)
        #expect(box.files.isEmpty)
    }

    @Test func aTakenNameGetsANumberAndTheOtherFileIsKept() throws {
        let box = try Sandbox(), first = UUID(), second = UUID()
        try box.write("the user's own file", name)
        #expect(try box.export(first, "one") == .written("2026-03-04 0905 Planning 2.md"))
        #expect(try box.export(second, "two") == .written("2026-03-04 0905 Planning 3.md"))
        #expect(try box.export(first, "one again") == .written("2026-03-04 0905 Planning 2.md"))
        #expect(try box.read(name) == "the user's own file")
        #expect(try box.read("2026-03-04 0905 Planning 3.md") == "two")
        #expect(box.files.count == 3)
    }

    @Test func renamingFollowsTheTitleOnlyToAFreeName() throws {
        let box = try Sandbox(), id = UUID()
        _ = try box.export(id, "one")
        #expect(try box.export(id, title: "Roadmap", "two") == .written("2026-03-04 0905 Roadmap.md"))
        #expect(box.files == ["2026-03-04 0905 Roadmap.md"])
        // Only the case changes, which is the same file on most Macs.
        #expect(try box.export(id, title: "ROADMAP", "three") == .written("2026-03-04 0905 ROADMAP.md"))
        #expect(box.files == ["2026-03-04 0905 ROADMAP.md"])
        try box.write("the user's own file", "2026-03-04 0905 Budget.md")
        #expect(try box.export(id, title: "Budget", "four") == .written("2026-03-04 0905 ROADMAP.md"))
        #expect(try box.read("2026-03-04 0905 ROADMAP.md") == "four")
        #expect(try box.read("2026-03-04 0905 Budget.md") == "the user's own file")
    }

    @Test func aMissingFolderIsNotRecreatedOrMistakenForADeletedFile() throws {
        let box = try Sandbox(), id = UUID()
        _ = try box.export(id, "one")
        let away = box.root.appendingPathComponent("Unplugged")
        try FileManager.default.moveItem(at: box.folder, to: away)
        #expect(throws: (any Error).self) { try box.export(id, "two") }
        #expect(!FileManager.default.fileExists(atPath: box.folder.path))
        #expect(box.exporter.pending.keys.contains(id))
        try FileManager.default.moveItem(at: away, to: box.folder)
        #expect(try box.export(id, "two") == .written(name))
        #expect(try box.read(name) == "two")
    }

    /// The app can be killed between writing a file and recording that it did.
    @Test func aCrashHalfwayNeitherDuplicatesNorAbandonsTheFile() throws {
        let box = try Sandbox(), id = UUID()
        let state = box.root.appendingPathComponent("automatic-export.plist")
        func crash(during step: () throws -> Void) throws {
            try step()
            _ = box.exporter.finish(timeout: 5)
            // Put back the record as it was just before the folder was changed.
            var saved = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: state), format: nil) as? [Any])
            var entry = try #require(saved[1] as? [String: Any])
            entry["nextName"] = entry["name"]
            entry["nextHash"] = entry["hash"]
            for (key, value) in before { entry[key] = value }
            for key in ["name", "hash"] where before[key] == nil { entry[key] = nil }
            saved[1] = entry
            try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0).write(to: state)
            box.exporter = FolderExporter(rootDirectoryURL: box.root)
            box.exporter.turnOn()
        }
        var before: [String: Any] = [:]
        try crash(during: { _ = try box.export(id, "one") })
        #expect(try box.export(id, "one") == .written(name))
        #expect(box.files == [name])

        _ = box.exporter.finish(timeout: 5)
        let saved = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: state), format: nil) as? [Any])
        before = try #require(saved[1] as? [String: Any]).filter { ["name", "hash", "title"].contains($0.key) }
        try crash(during: { _ = try box.export(id, title: "Roadmap", "two") })
        #expect(try box.export(id, title: "Roadmap", "three") == .written("2026-03-04 0905 Roadmap.md"))
        #expect(box.files == ["2026-03-04 0905 Roadmap.md"])
        #expect(try box.read("2026-03-04 0905 Roadmap.md") == "three")
    }

    @Test func anotherFolderGetsOnlyMeetingsThatWereNotExportedYet() throws {
        let box = try Sandbox(), id = UUID()
        let other = box.root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        _ = try box.export(id, "one")
        #expect(try box.export(id, "two", to: other) == .skipped)
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
        #expect(try box.read(name) == "one")
        #expect(try box.export(id, "three") == .written(name))
    }

    @Test func runsFinishInOrderAndANewerChangeStaysPending() throws {
        let box = try Sandbox(), id = UUID()
        box.exporter.expect(id)
        let folder = ExportFolder(url: box.folder)
        var last = 0
        for number in 1...20 {
            #expect(box.exporter.markChanged(id, hasContent: true))
            last = try #require(box.exporter.pending[id])
            let revision = last
            box.exporter.run(in: folder, snapshots: {
                [ExportSnapshot(id: id, date: Self.date, title: "Planning", markdown: "\(number)", revision: revision)]
            }, completion: { _ in })
        }
        #expect(box.exporter.markChanged(id, hasContent: true))
        #expect(box.exporter.finish(timeout: 20))
        #expect(try box.read(name) == "20")
        #expect(try #require(box.exporter.pending[id]) > last)
    }

    @Test func fileNamesAreSafeEverywhere() {
        #expect(ExportFileName.title("Q1/Q2: \"Plan\" <draft>|v2?*#^[x]\\y") == "Q1 Q2 Plan draft v2 x y")
        #expect(ExportFileName.title("  ..hidden\nline\t two.. ") == "hidden line two")
        for empty in ["", " \n ", "...", "???", "[[]]"] { #expect(ExportFileName.title(empty) == "Meeting") }
        #expect(ExportFileName.title("Rozmowa z Łukaszem 👩‍💻") == "Rozmowa z Łukaszem 👩‍💻")
        let long = ExportFileName.title(String(repeating: "👩‍👩‍👧 会", count: 80))
        #expect(long.utf8.count <= 120 && long.utf8.count > 90 && !long.contains("\u{FFFD}"))
        #expect(long.allSatisfy { "👩‍👩‍👧 会".contains($0) })
        #expect(ExportFileName.stamp(Self.date) == "2026-03-04 0905")
    }

    @Test func aFolderInTheTrashIsMissing() throws {
        let box = try Sandbox()
        let trash = box.root.appendingPathComponent(".Trash/Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: trash.deletingLastPathComponent(), withIntermediateDirectories: true)
        let picked = ExportFolder(url: box.folder)
        try FileManager.default.moveItem(at: box.folder, to: trash)
        #expect(picked.locate() == nil)
    }
}

/// When meetings are exported, through the controller.
@MainActor
struct AutomaticExportTests {
    private final class NoCapture: SystemAudioTapping, MicrophoneCapturing, @unchecked Sendable {
        func requestPermission() async -> Bool { true }
        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {}
        func stop() {}
    }

    @MainActor private final class App {
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let root: URL
        let folder: URL
        var controller: MeetingController

        init(exporting: Bool = true) throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            root = FileManager.default.temporaryDirectory.appendingPathComponent("AutomaticExport-\(suite)", isDirectory: true)
            folder = root.appendingPathComponent("Vault", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            controller = Self.launch(root, defaults)
            if exporting { controller.automaticExport.use(folder) }
        }

        deinit {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        private static func launch(_ root: URL, _ defaults: UserDefaults) -> MeetingController {
            let controller = MeetingController(store: MeetingStore(directoryURL: root.appendingPathComponent("store")),
                                               preferences: defaults, systemTap: NoCapture(), microphone: NoCapture())
            controller.useOnDeviceSummaryModel = false
            controller.automaticExport.delay = .milliseconds(60)
            return controller
        }

        func relaunch() {
            _ = controller.flushPendingSavesForQuit()
            controller = Self.launch(root, defaults)
        }

        /// A recording in progress, saved the way starting one saves it.
        func begin(_ meeting: MeetingRecord) {
            controller.meetings.insert(meeting, at: 0)
            controller.activeMeetingID = meeting.id
            controller.phase = .recording(.liveCall)
            controller.updateMeetingTitle(meetingID: meeting.id, newTitle: meeting.title)
        }

        func stop() async throws {
            controller.stopRecording()
            try await waitUntil { self.controller.phase == .idle }
        }

        func settle() async throws {
            for meeting in controller.meetings where !meeting.segments.isEmpty {
                await controller.drainNotes(for: meeting.id)
                await controller.drainSummary(for: meeting.id)
            }
            try await waitUntil { self.controller.automaticExport.isSettled }
            await Task.yield()
        }

        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(15)
            while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(condition())
        }

        var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
        func text(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
    }

    private func meeting(_ title: String = "Planning", source: String = "System Audio") -> MeetingRecord {
        let speaker = SpeakerProfile(label: "Ana", colorHex: "#FF5500")
        let lines = ["We decided to ship the release on Friday.", "Sam will write the release notes by Thursday."].enumerated().map {
            TranscriptSegment(speakerId: speaker.id, text: $1, startTime: Double($0) * 5, endTime: Double($0) * 5 + 4)
        }
        return MeetingRecord(title: title, createdAt: FolderExporterTests.date, durationSeconds: 9, sourceName: source,
                             speakers: [speaker], segments: lines)
    }

    private let name = "2026-03-04 0905 Planning.md"

    /// Most recordings are never named, and their title only repeats the date.
    @Test func untitledRecordingIsNotNamedAfterTheDateTwice() async throws {
        let app = try App()
        let recording = meeting(MeetingRecord.automaticTitle(for: FolderExporterTests.date))
        app.begin(recording)
        try await app.stop()
        try await app.settle()
        #expect(app.files == ["2026-03-04 0905 Meeting.md"])
        app.controller.updateMeetingTitle(meetingID: recording.id, newTitle: "Roadmap")
        try await app.settle()
        #expect(app.files == ["2026-03-04 0905 Roadmap.md"])
        #expect(!meeting("Mar 4, 9:05 AM with Ana").hasAutomaticTitle)
    }

    @Test func offByDefaultAndRememberedOnceChosen() async throws {
        let app = try App(exporting: false)
        #expect(app.controller.automaticExport.folderURL == nil)
        app.begin(meeting())
        try await app.stop()
        try await app.settle()
        #expect(app.files.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: app.root.appendingPathComponent("store/automatic-export.plist").path))

        // Turning it on leaves the earlier meeting alone, also when that one changes later.
        app.controller.automaticExport.use(app.folder)
        app.controller.addNote("Later", to: app.controller.meetings[0].id, at: nil)
        try await app.settle()
        #expect(app.files.isEmpty)
        app.relaunch()
        #expect(app.controller.automaticExport.folderURL?.lastPathComponent == "Vault")
        try await app.settle()
        #expect(app.files.isEmpty)

        app.controller.automaticExport.turnOff()
        app.relaunch()
        #expect(app.controller.automaticExport.folderURL == nil)
    }

    @Test func aRecordingIsExportedWhenItEndsAndFollowsLaterChanges() async throws {
        let app = try App()
        let record = meeting()
        app.begin(record)
        app.controller.addNote("During the call", to: record.id, at: 1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(app.files.isEmpty)

        try await app.stop()
        try await app.settle()
        #expect(app.files == [name])
        let first = try app.text(name)
        #expect(first == app.controller.meetings[0].exportMarkdown())
        #expect(first.contains("## Summary") && first.contains("During the call") && !first.contains("interrupted"))

        try app.controller.saveSpeaker(meetingID: record.id, speakerID: record.speakers[0].id, name: "Beata", remember: false)
        app.controller.correctTranscript(meetingID: record.id, segmentID: record.segments[0].id,
                                         replacing: record.segments[0].text, with: "We decided to ship on Monday.")
        app.controller.updateMeetingTitle(meetingID: record.id, newTitle: "Release: plan")
        try await app.settle()
        #expect(app.files == ["2026-03-04 0905 Release plan.md"])
        let updated = try app.text(app.files[0])
        #expect(updated == app.controller.meetings[0].exportMarkdown())
        #expect(updated.contains("Beata") && updated.contains("Monday") && updated.contains("## Summary"))
    }

    @Test func englishOnlyIsHonoured() async throws {
        let app = try App()
        app.controller.englishOnlyTranscript = true
        var record = meeting()
        record.segments[0].translatedText = "The English wording."
        app.begin(record)
        try await app.stop()
        try await app.settle()
        #expect(try app.text(name) == app.controller.meetings[0].exportMarkdown(englishOnly: true))
    }

    @Test func demoAndEmptyMeetingsAreSkipped() async throws {
        let app = try App()
        app.begin(meeting(source: MeetingRecord.demoSourceName))
        try await app.stop()
        let empty = MeetingRecord(title: "Empty", createdAt: FolderExporterTests.date)
        app.begin(empty)
        try await app.stop()
        try await app.settle()
        #expect(app.files.isEmpty)
        // A note makes the second one worth exporting.
        app.controller.addNote("Nobody came", to: empty.id, at: nil)
        try await app.settle()
        #expect(app.files == ["2026-03-04 0905 Empty.md"])
    }

    @Test func removingKeepsTheFileAndUndoMakesNoCopy() async throws {
        let app = try App()
        let record = meeting()
        app.begin(record)
        try await app.stop()
        try await app.settle()
        let removed = app.controller.deleteMeetings(ids: [record.id])
        try await app.settle()
        #expect(app.files == [name])
        app.controller.restoreMeetings(removed, selecting: record.id)
        app.controller.automaticExport.use(app.folder)  // picking the same folder again changes nothing
        app.controller.addNote("Still followed", to: record.id, at: nil)
        try await app.settle()
        #expect(app.files == [name])
        #expect(try app.text(name).contains("Still followed"))
    }

    @Test func aMissingFolderShowsOneBannerAndCatchesUp() async throws {
        let app = try App()
        let away = app.root.appendingPathComponent(".Trash", isDirectory: true).appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: away.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await app.settle()
        try FileManager.default.moveItem(at: app.folder, to: away)

        let first = meeting(), second = meeting("Budget")
        app.begin(first)
        try await app.stop()
        try await app.waitUntil { app.controller.automaticExport.problem != nil }
        #expect(app.controller.errorBanner?.contains("The folder is missing") == true)
        app.controller.errorBanner = nil
        app.begin(second)
        try await app.stop()
        try await app.settle()
        #expect(app.controller.errorBanner == nil)
        #expect(!FileManager.default.fileExists(atPath: app.folder.path))
        #expect(app.controller.meetings.count == 2)

        // The next export brings the first meeting along.
        try FileManager.default.moveItem(at: away, to: app.folder)
        app.controller.addNote("Back", to: second.id, at: nil)
        try await app.settle()
        #expect(app.files == ["2026-03-04 0905 Budget.md", name])
        try await app.waitUntil { app.controller.automaticExport.problem == nil }
    }

    @Test func aFolderWithoutWritePermissionIsReportedAndRetriedAtLaunch() async throws {
        let app = try App()
        try await app.settle()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: app.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.folder.path) }
        app.begin(meeting())
        try await app.stop()
        try await app.waitUntil { app.controller.errorBanner?.contains("permission") == true }
        #expect(app.files.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.folder.path)
        app.relaunch()
        try await app.settle()
        #expect(app.files == [name])
    }

    @Test func aRenamedFolderIsFollowed() async throws {
        let app = try App()
        try await app.settle()
        let renamed = app.root.appendingPathComponent("Renamed vault", isDirectory: true)
        try FileManager.default.moveItem(at: app.folder, to: renamed)
        app.begin(meeting())
        try await app.stop()
        try await app.settle()
        #expect(try FileManager.default.contentsOfDirectory(atPath: renamed.path) == [name])
        #expect(!FileManager.default.fileExists(atPath: app.folder.path))
        try await app.waitUntil { app.controller.automaticExport.folderURL?.lastPathComponent == "Renamed vault" }
    }

    @Test func waitingExportsAreFinishedOnQuitOrAtTheNextLaunch() async throws {
        let app = try App()
        app.controller.automaticExport.delay = .seconds(60)
        let record = meeting()
        app.begin(record)
        try await app.stop()
        #expect(app.files.isEmpty)
        _ = app.controller.flushPendingSavesForQuit()
        #expect(app.files == [name])

        // The folder is away at quit and back at the next launch.
        let away = app.root.appendingPathComponent(".Trash", isDirectory: true).appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: away.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: app.folder, to: away)
        app.controller.addNote("Written before quitting", to: record.id, at: nil)
        _ = await app.controller.finishAndFlushForQuit()
        try FileManager.default.moveItem(at: away, to: app.folder)
        app.relaunch()
        try await app.settle()
        #expect(app.files == [name])
        #expect(try app.text(name).contains("Written before quitting"))
    }

    @Test func aRecordingCutOffByACrashIsExportedAtTheNextLaunch() async throws {
        let app = try App()
        let record = meeting()
        app.begin(record)
        app.relaunch()  // without stopping
        try await app.settle()
        #expect(app.files == [name])
        #expect(try app.text(name).contains("Recording was interrupted"))
    }
}
