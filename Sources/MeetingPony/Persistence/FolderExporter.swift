import CryptoKit
import Darwin
import Foundation

/// One version of a finished meeting, ready to be written to the export folder.
struct ExportSnapshot: Sendable {
    let id: UUID
    let date: Date
    let title: String
    let markdown: String
    /// The change this version includes. A newer change stays pending after this one is written.
    var revision = 0
}

/// The folder the user picked. The bookmark finds it again after it is renamed or moved.
struct ExportFolder: Equatable, Sendable {
    /// Where the folder was when it was picked. Also tells exports to different folders apart.
    let path: String
    var bookmark: Data?

    init(path: String, bookmark: Data?) {
        self.path = path
        self.bookmark = bookmark
    }

    init(url: URL) {
        self.init(path: url.standardizedFileURL.path, bookmark: try? url.bookmarkData())
    }

    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    /// Finds the folder without mounting a drive or creating anything. Can be slow on a network volume.
    func locate() -> (url: URL, bookmark: Data?)? {
        if let bookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                  bookmarkDataIsStale: &stale), Self.isUsable(url) {
                return (url, stale ? (try? url.bookmarkData()) ?? bookmark : bookmark)
            }
        }
        let original = URL(fileURLWithPath: path, isDirectory: true)
        return Self.isUsable(original) ? (original, (try? original.bookmarkData()) ?? bookmark) : nil
    }

    /// A bookmark follows a deleted folder into the Trash, where nothing should be exported.
    static func isUsable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            && !url.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}

/// `YYYY-MM-DD HHmm Title.md`, safe on macOS, Windows and iCloud, and in Obsidian links.
enum ExportFileName {
    static let fallbackTitle = "Meeting"
    private static let maxTitleBytes = 120

    static func title(_ raw: String) -> String {
        var removed = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]")
        removed.formUnion(.controlCharacters.subtracting(CharacterSet(charactersIn: "\u{200C}\u{200D}")))  // joiners shape text and emoji
        removed.formUnion(.newlines)
        let trimmed = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "."))
        // A space keeps the words on both sides apart.
        let words = raw.precomposedStringWithCanonicalMapping.components(separatedBy: removed).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: trimmed)
        var title = "", bytes = 0
        for character in words {
            bytes += character.utf8.count
            guard bytes <= maxTitleBytes else { break }
            title.append(character)
        }
        title = title.trimmingCharacters(in: trimmed)
        return title.isEmpty ? fallbackTitle : title
    }

    static func stamp(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.dateFormat = "yyyy-MM-dd HHmm"
        return format.string(from: date)
    }

    /// The date and time an exported file already has, so a changed time zone doesn't rename it.
    static func stamp(of fileName: String) -> String { String(fileName.prefix(15)) }
}

/// Writes meetings to the user's folder and remembers what it wrote.
///
/// The files belong to the user as soon as they exist. A file is only replaced or renamed while its
/// contents are exactly what was last written here. Once it was edited, moved or deleted, that
/// meeting is left alone for good.
///
/// All folder access runs on one serial queue, so versions of a meeting can't overtake each other.
final class FolderExporter: @unchecked Sendable {
    enum Outcome: Equatable {
        case written(String)
        case unchanged
        /// The user edited, moved or deleted the file.
        case leftAlone
        /// Not a meeting to export, or it was exported to a folder used earlier.
        case skipped
    }

    struct RunResult: Sendable {
        let folder: ExportFolder
        /// Where the folder is now, or nil if it couldn't be found.
        let url: URL?
        let bookmark: Data?
        let failure: String?
    }

    private struct Entry: Codable {
        /// `ExportFolder.path` of the folder the file is in.
        var folder: String?
        var name: String?
        var title: String?
        var hash: String?
        // Saved before the folder is touched, so a crash halfway can't make the app mistake its own
        // file for someone else's, or write a second copy.
        var nextName: String?
        var nextHash: String?
        /// The latest change that isn't in the file yet, or 0.
        var pending = 0
        var stopped = false

        var isExported: Bool { hash != nil || nextHash != nil }
    }

    private enum Failure: Error { case folderMissing }

    private let stateURL: URL
    private let queue = DispatchQueue(label: "com.meetingpony.folder-export", qos: .utility)
    private let stateQueue = DispatchQueue(label: "com.meetingpony.folder-export-state", qos: .utility)
    private let lock = NSLock()
    // Guarded by `lock`, which is never held during file access:
    private var entries: [UUID: Entry] = [:]
    private var revision = 0
    private var isOn = false
    private var unfinishedRuns = 0

    init(rootDirectoryURL: URL) {
        // Not `.json`: a store can keep its meetings in this same folder.
        stateURL = rootDirectoryURL.appendingPathComponent("automatic-export.plist")
    }

    // MARK: - Which meetings to export

    /// Reads what was exported before. Without that record, existing files count as the user's own.
    func turnOn() {
        let isLoaded = lock.withLock { isOn || !entries.isEmpty }
        let saved = isLoaded ? nil : (try? Data(contentsOf: stateURL))
            .flatMap { try? PropertyListDecoder().decode([UUID: Entry].self, from: $0) }
        lock.withLock {
            if let saved { entries = saved }
            revision = max(revision, entries.values.map(\.pending).max() ?? 0)
            isOn = true
        }
    }

    /// Forgets waiting meetings. Files already written are remembered, for the same folder later.
    func turnOff() {
        lock.withLock {
            isOn = false
            entries = entries.filter { $0.value.isExported }
            for id in entries.keys { entries[id]?.pending = 0 }
        }
        saveStateSoon()
    }

    /// Notes that a meeting began while export was on, so it is exported even after a crash.
    func expect(_ id: UUID) {
        let isNew = lock.withLock {
            guard isOn, entries[id] == nil else { return false }
            entries[id] = Entry()
            return true
        }
        if isNew { saveStateSoon() }
    }

    /// True for a meeting that began while export was on and hasn't been written yet.
    func isExpected(_ id: UUID) -> Bool {
        lock.withLock { entries[id].map { !$0.isExported && !$0.stopped } ?? false }
    }

    /// Marks a meeting for the next run. False if it isn't one to export. A meeting without
    /// content waits, but an exported file still follows its meeting when the content goes.
    func markChanged(_ id: UUID, hasContent: Bool) -> Bool {
        var wasPending = false
        let marked = lock.withLock {
            guard isOn, let entry = entries[id], !entry.stopped, entry.isExported || hasContent else { return false }
            wasPending = entry.pending > 0
            revision += 1
            entries[id]?.pending = revision
            return true
        }
        // Kept on disk as well, so a change that isn't exported before quitting is next time.
        if marked, !wasPending { saveStateSoon() }
        return marked
    }

    /// Meetings waiting to be exported, with their latest change.
    var pending: [UUID: Int] {
        lock.withLock { entries.filter { $0.value.pending > 0 && !$0.value.stopped }.mapValues(\.pending) }
    }

    // MARK: - Running

    var isBusy: Bool { lock.withLock { unfinishedRuns > 0 } }

    /// Exports in the order called. `snapshots` runs on the export queue, so rendering doesn't hold up the caller.
    func run(in folder: ExportFolder, snapshots: @escaping @Sendable () -> [ExportSnapshot],
             completion: @escaping @Sendable (RunResult) -> Void) {
        lock.withLock { unfinishedRuns += 1 }
        queue.async { [self] in
            let result = export(snapshots, to: folder)
            lock.withLock { unfinishedRuns -= 1 }
            completion(result)
        }
    }

    func locate(_ folder: ExportFolder, completion: @escaping @Sendable (RunResult) -> Void) {
        queue.async {
            let found = folder.locate()
            completion(RunResult(folder: folder, url: found?.url, bookmark: found?.bookmark,
                                 failure: found == nil ? Self.message(for: Failure.folderMissing, folder: folder) : nil))
        }
    }

    /// Waits for the runs already started. False if they take longer, for example on a stalled network drive.
    func finish(timeout: TimeInterval) -> Bool {
        defer { stateQueue.sync {} }
        guard isBusy else { return true }
        let marker = DispatchWorkItem {}
        queue.async(execute: marker)
        return marker.wait(timeout: .now() + timeout) == .success
    }

    private func export(_ snapshots: () -> [ExportSnapshot], to folder: ExportFolder) -> RunResult {
        guard let found = folder.locate() else {
            return RunResult(folder: folder, url: nil, bookmark: folder.bookmark,
                             failure: Self.message(for: Failure.folderMissing, folder: folder))
        }
        var failure: Error?
        if !FileManager.default.isWritableFile(atPath: found.url.path) {
            failure = CocoaError(.fileWriteNoPermission)
        } else {
            for snapshot in snapshots() {
                do {
                    _ = try export(snapshot, to: found.url, folderID: folder.path)
                } catch {
                    failure = failure ?? error  // stays pending
                }
            }
        }
        return RunResult(folder: folder, url: found.url, bookmark: found.bookmark,
                         failure: failure.map { Self.message(for: $0, folder: folder) })
    }

    private static func message(for error: Error, folder: ExportFolder) -> String {
        let reason: String
        switch error {
        case Failure.folderMissing: reason = "The folder is missing or its drive isn’t connected."
        case CocoaError.fileWriteNoPermission, CocoaError.fileReadNoPermission, POSIXError.EACCES, POSIXError.EPERM:
            reason = "Meeting Pony doesn’t have permission to write there."
        case CocoaError.fileWriteOutOfSpace, POSIXError.ENOSPC: reason = "The disk is full."
        default: reason = error.localizedDescription
        }
        return "Couldn’t export to “\(folder.name)”. \(reason) The meeting is saved in Meeting Pony, which tries again at the next export or launch."
    }

    // MARK: - Writing one meeting

    /// Creates, updates or renames one meeting's file. Call on the export queue, or from a test.
    @discardableResult
    func export(_ snapshot: ExportSnapshot, to folder: URL, folderID: String) throws -> Outcome {
        guard var entry = lock.withLock({ isOn ? entries[snapshot.id] : nil }), !entry.stopped else { return .skipped }
        let data = Data(snapshot.markdown.utf8)
        let hash = Self.hash(data)
        let title = ExportFileName.title(snapshot.title)

        if entry.folder != folderID {
            guard entry.hash == nil else {
                commit(entry, for: snapshot)
                return .skipped
            }
            entry = Entry(folder: folderID)
        }
        if entry.hash == hash, entry.title == title, entry.nextHash == nil {
            commit(entry, for: snapshot)
            return .unchanged
        }

        guard let current = try ownFile(of: entry, in: folder) else {
            guard entry.hash == nil else { return leaveAlone(entry, snapshot) }
            let name = try create(data, hash: hash, title: title, entry: entry, snapshot: snapshot, in: folder)
            return .written(name)
        }

        let wanted = title == entry.title ? current.name : "\(ExportFileName.stamp(of: current.name)) \(title).md"
        entry.name = current.name
        entry.hash = current.hash
        entry.nextName = wanted
        entry.nextHash = hash
        try commitIntent(entry, for: snapshot)
        if current.hash != hash {
            guard try replace(current.name, with: data, ifStill: current.hash, in: folder) else {
                return leaveAlone(entry, snapshot)
            }
        }
        let isInPlace = try wanted == current.name
            || moveIfFree(folder.appendingPathComponent(current.name), to: folder.appendingPathComponent(wanted))
        if isInPlace {
            entry.name = wanted
            entry.title = title
        }
        entry.hash = hash
        entry.nextName = nil
        entry.nextHash = nil
        commit(entry, for: snapshot)
        return .written(entry.name ?? wanted)
    }

    /// The meeting's file, if its contents are still what was written here.
    private func ownFile(of entry: Entry, in folder: URL) throws -> (name: String, hash: String)? {
        for name in [entry.name, entry.nextName].compactMap({ $0 }) {
            guard let found = try contentHash(of: folder.appendingPathComponent(name)) else { continue }
            if found == entry.hash || found == entry.nextHash { return (name, found) }
        }
        // A drive unplugged just now isn't a deleted file.
        guard ExportFolder.isUsable(folder) else { throw Failure.folderMissing }
        return nil
    }

    private func leaveAlone(_ entry: Entry, _ snapshot: ExportSnapshot) -> Outcome {
        var entry = entry
        entry.stopped = true
        commit(entry, for: snapshot)
        return .leftAlone
    }

    private func create(_ data: Data, hash: String, title: String, entry: Entry, snapshot: ExportSnapshot,
                        in folder: URL) throws -> String {
        var entry = entry
        let base = "\(ExportFileName.stamp(snapshot.date)) \(title)"
        let temporary = try writeTemporary(data, in: folder)
        defer { try? FileManager.default.removeItem(at: temporary) }
        for number in 1...999 {
            let name = number == 1 ? "\(base).md" : "\(base) \(number).md"
            let url = folder.appendingPathComponent(name)
            guard !Self.exists(url) else { continue }
            entry.nextName = name
            entry.nextHash = hash
            entry.title = title
            try commitIntent(entry, for: snapshot)
            guard try moveIfFree(temporary, to: url) else { continue }
            entry.name = name
            entry.hash = hash
            entry.nextName = nil
            entry.nextHash = nil
            commit(entry, for: snapshot)
            return name
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Swaps in new contents, keeping the file's creation date and Finder tags. The check comes
    /// last, right before the swap, so an edit made while the new contents were written is kept.
    private func replace(_ name: String, with data: Data, ifStill hash: String, in folder: URL) throws -> Bool {
        let url = folder.appendingPathComponent(name)
        let temporary = try writeTemporary(data, in: folder)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard try contentHash(of: url) == hash else {
            guard ExportFolder.isUsable(folder) else { throw Failure.folderMissing }
            return false
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        return true
    }

    /// Hidden, and in the same folder so that moving it into place is atomic.
    private func writeTemporary(_ data: Data, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(".meeting-pony-\(UUID().uuidString).tmp")
        do {
            try data.write(to: url, options: .withoutOverwriting)
        } catch {
            try? FileManager.default.removeItem(at: url)
            guard ExportFolder.isUsable(folder) else { throw Failure.folderMissing }
            throw error
        }
        return url
    }

    /// Never replaces another file. False if the name is taken.
    private func moveIfFree(_ source: URL, to destination: URL) throws -> Bool {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        switch errno {
        case EEXIST:
            // The same file when only upper and lower case differ.
            guard let a = Self.status(source), let b = Self.status(destination),
                  a.st_dev == b.st_dev, a.st_ino == b.st_ino else { return false }
        case ENOTSUP, EINVAL:
            // Some network and USB formats have no exclusive move.
            guard !Self.exists(destination) else { return false }
        case let code:
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard rename(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }

    private static func status(_ url: URL) -> stat? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info : nil
    }

    private static func exists(_ url: URL) -> Bool { status(url) != nil }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Nil only if there is no file. Any other problem throws, so it isn't mistaken for a deletion.
    private func contentHash(of url: URL) throws -> String? {
        do {
            return Self.hash(try Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
    }

    // MARK: - Remembering what was written

    /// Records a finished step, unless a newer change arrived meanwhile and is still pending.
    private func commit(_ entry: Entry, for snapshot: ExportSnapshot) {
        update(entry, for: snapshot, isDone: true)
        saveStateSoon()
    }

    private func commitIntent(_ entry: Entry, for snapshot: ExportSnapshot) throws {
        update(entry, for: snapshot, isDone: false)
        try stateQueue.sync { try writeState() }
    }

    private func update(_ entry: Entry, for snapshot: ExportSnapshot, isDone: Bool) {
        lock.withLock {
            var entry = entry
            let latest = entries[snapshot.id]?.pending ?? 0
            entry.pending = isDone && latest == snapshot.revision ? 0 : latest
            entries[snapshot.id] = entry
        }
    }

    private func saveStateSoon() {
        stateQueue.async { [self] in try? writeState() }
    }

    /// Only on `stateQueue`, so an older record can't replace a newer one.
    private func writeState() throws {
        let entries = lock.withLock { self.entries }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(entries).write(to: stateURL, options: .atomic)
    }
}
