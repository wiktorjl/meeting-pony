import AppKit
import Foundation

/// Decides when finished meetings go to the folder the user picked. `FolderExporter` does the file work.
@MainActor
final class AutomaticExport: ObservableObject {
    private static let pathKey = "automaticExportFolder"
    private static let bookmarkKey = "automaticExportBookmark"

    /// The folder's last known location, or nil while automatic export is off.
    @Published private(set) var folderURL: URL?
    /// Why the last export failed, until one works again.
    @Published private(set) var problem: String?

    weak var controller: MeetingController?
    /// Typing and a summary that is still being refined settle first.
    var delay: Duration = .seconds(2)

    private var folder: ExportFolder?
    private let exporter: FolderExporter
    private let preferences: UserDefaults?
    private var debounce: Task<Void, Never>?
    private var gaveUpWaiting = false

    init(rootDirectoryURL: URL, preferences: UserDefaults?) {
        exporter = FolderExporter(rootDirectoryURL: rootDirectoryURL)
        self.preferences = preferences
        guard let path = preferences?.string(forKey: Self.pathKey) else { return }
        folder = ExportFolder(path: path, bookmark: preferences?.data(forKey: Self.bookmarkKey))
        folderURL = URL(fileURLWithPath: path, isDirectory: true)
        exporter.turnOn()
    }

    // MARK: - Folder

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Folder for Automatic Export"
        panel.message = "Meetings that finish from now on are saved here as Markdown."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folderURL
        if panel.runModal() == .OK, let url = panel.url { use(url) }
    }

    /// Exports meetings that finish from now on to `url`. Earlier meetings stay where they are.
    func use(_ url: URL) {
        if folder == nil || url.resolvingSymlinksInPath().path != folderURL?.resolvingSymlinksInPath().path {
            // Changes made before the switch still belong in the previous folder.
            if debounce != nil { run() }
            let picked = ExportFolder(url: url)
            folder = picked
            folderURL = url
            problem = nil
            save(picked)
            exporter.turnOn()
        }
        run()
    }

    /// Leaves the exported files in place.
    func turnOff() {
        debounce?.cancel()
        debounce = nil
        folder = nil
        folderURL = nil
        problem = nil
        preferences?.removeObject(forKey: Self.pathKey)
        preferences?.removeObject(forKey: Self.bookmarkKey)
        exporter.turnOff()
    }

    func showInFinder() {
        guard let folder else { return }
        exporter.locate(folder) { result in
            Task { @MainActor [weak self] in
                self?.adopt(result)
                if let url = result.url {
                    NSWorkspace.shared.open(url)
                } else {
                    self?.controller?.errorBanner = result.failure
                }
            }
        }
    }

    private func save(_ folder: ExportFolder) {
        preferences?.set(folder.path, forKey: Self.pathKey)
        preferences?.set(folder.bookmark, forKey: Self.bookmarkKey)
    }

    /// Follows a folder that was renamed or moved.
    private func adopt(_ result: FolderExporter.RunResult) {
        guard let folder, folder.path == result.folder.path, let url = result.url else { return }
        if folderURL != url { folderURL = url }
        if folder.bookmark != result.bookmark {
            self.folder?.bookmark = result.bookmark
            if let updated = self.folder { save(updated) }
        }
    }

    // MARK: - Meetings

    /// Every change to a meeting is saved, so this sees it finish and sees every later edit.
    func meetingSaved(_ meeting: MeetingRecord) {
        guard folder != nil, !meeting.isDemo else { return }
        let isActive = meeting.id == controller?.activeMeetingID
        if isActive { exporter.expect(meeting.id) }
        guard !isActive || meeting.endedAt != nil,
              exporter.markChanged(meeting.id, hasContent: meeting.hasExportableContent) else { return }
        gaveUpWaiting = false
        debounce?.cancel()
        debounce = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.run()
        }
    }

    /// After the meetings are loaded: exports what a quit, a crash or a missing folder left behind.
    func resume() {
        guard let folder, let controller else { return }
        for meeting in controller.meetings where meeting.id != controller.activeMeetingID && exporter.isExpected(meeting.id) {
            _ = exporter.markChanged(meeting.id, hasContent: meeting.hasExportableContent)
        }
        let pending = exporter.pending
        if controller.meetings.contains(where: { pending[$0.id] != nil }) {
            run()
        } else {
            exporter.locate(folder) { result in Task { @MainActor [weak self] in self?.adopt(result) } }
        }
    }

    private func run() {
        debounce?.cancel()
        debounce = nil
        guard let folder, let controller else { return }
        let pending = exporter.pending
        // A meeting removed meanwhile isn't found here, and stays pending in case it's restored.
        let meetings = controller.meetings.filter {
            pending[$0.id] != nil && ($0.id != controller.activeMeetingID || $0.endedAt != nil)
        }
        let englishOnly = controller.englishOnlyTranscript
        exporter.run(in: folder, snapshots: {
            meetings.map {
                // The file name already starts with the date and time.
                ExportSnapshot(id: $0.id, date: $0.createdAt, title: $0.hasAutomaticTitle ? "" : $0.title,
                               markdown: $0.exportMarkdown(englishOnly: englishOnly), revision: pending[$0.id] ?? 0)
            }
        }, completion: { result in
            Task { @MainActor [weak self] in self?.finished(result) }
        })
    }

    private func finished(_ result: FolderExporter.RunResult) {
        guard folder?.path == result.folder.path else { return }
        adopt(result)
        let previous = problem
        problem = result.failure
        if let failure = result.failure {
            // One banner until exporting works again, not one per attempt.
            if previous == nil { controller?.errorBanner = failure }
        } else if let previous, controller?.errorBanner == previous {
            controller?.errorBanner = nil
        }
    }

    // MARK: - Quitting

    /// True when nothing is waiting or being written.
    var isSettled: Bool { debounce == nil && !exporter.isBusy }

    /// Anything not exported in time is picked up at the next launch.
    func finishForQuit(timeout: TimeInterval = 2) {
        guard folder != nil, !gaveUpWaiting else { return }
        if debounce != nil { run() }
        gaveUpWaiting = !exporter.finish(timeout: timeout)
    }

    func finishForQuit(until deadline: ContinuousClock.Instant) async {
        guard folder != nil else { return }
        if debounce != nil { run() }
        while exporter.isBusy, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        gaveUpWaiting = !exporter.finish(timeout: 0)
    }
}

extension MeetingRecord {
    static let demoSourceName = "Demo Conference Call (3 Speakers)"

    var isDemo: Bool { sourceName == Self.demoSourceName }
    var hasExportableContent: Bool { !segments.isEmpty || !userNotes.isEmpty }
}
