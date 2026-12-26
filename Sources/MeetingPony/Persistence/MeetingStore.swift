import Darwin
import Foundation

enum MeetingStoreError: LocalizedError, Equatable {
    case newerSchemaVersion(fileVersion: Int, supportedVersion: Int)

    var errorDescription: String? {
        switch self {
        case let .newerSchemaVersion(fileVersion, supportedVersion):
            return "This recording was saved by a newer version of Meeting Pony (schema v\(fileVersion); this app supports up to v\(supportedVersion)). Update Meeting Pony before modifying it so newer data isn’t lost."
        }
    }
}

/// Persists meeting records as JSON files inside ~/Library/Application Support/MeetingPony/meetings/
final class MeetingStore: @unchecked Sendable {
    struct LoadReport {
        let meetings: [MeetingRecord]
        let unreadableFiles: [URL]
        let directoryError: String?

        var hasProblems: Bool {
            directoryError != nil || !unreadableFiles.isEmpty
        }
    }

    private struct SchemaProbe: Decodable {
        let schemaVersion: Int?
    }

    private let directoryURL: URL
    let rootDirectoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.meetingpony.store", qos: .utility)
    private let pendingLock = NSLock()
    private var pending: [UUID: MeetingRecord] = [:]
    private var failedIDs: Set<UUID> = []
    private var consecutiveFailures = 0
    private var _lastSaveError: String?
    private var scheduledFlushWorkItem: DispatchWorkItem?
    private var writeFailureHandler: (@MainActor @Sendable (String) -> Void)?
    private var saveSucceededHandler: (@MainActor @Sendable () -> Void)?
    private var errorStateChangedHandler: (@MainActor @Sendable (String?) -> Void)?
    private var saveHandler: (@MainActor @Sendable (MeetingRecord) -> Void)?
    private let retryBaseDelay: TimeInterval
    private let retryMaxDelay: TimeInterval
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    let voiceProfileStore: VoiceProfileStore

    static var defaultRootDirectoryURL: URL {
        if let envDir = Diagnostics.environment("MEETINGPONY_STORE_DIR"), !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("MeetingPony", isDirectory: true)
    }

    init(
        directoryURL: URL? = nil,
        retryBaseDelay: TimeInterval = 2.0,
        retryMaxDelay: TimeInterval = 30.0
    ) {
        let profileRoot: URL
        if let directoryURL {
            self.directoryURL = directoryURL
            profileRoot = directoryURL
        } else if let envDir = Diagnostics.environment("MEETINGPONY_STORE_DIR"), !envDir.isEmpty {
            self.directoryURL = URL(fileURLWithPath: envDir, isDirectory: true)
            profileRoot = self.directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            profileRoot = appSupport.appendingPathComponent("MeetingPony", isDirectory: true)
            self.directoryURL = profileRoot.appendingPathComponent("meetings", isDirectory: true)
        }
        self.rootDirectoryURL = profileRoot
        self.retryBaseDelay = max(0.01, retryBaseDelay)
        self.retryMaxDelay = max(self.retryBaseDelay, retryMaxDelay)
        voiceProfileStore = VoiceProfileStore(directoryURL: profileRoot.appendingPathComponent("voices", isDirectory: true))
        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601

        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601

        // Transcripts are for this account only, including folders created by older versions.
        let files = FileManager.default
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for folder in Set([profileRoot, self.directoryURL]) {
            try? files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: ownerOnly)
            try? files.setAttributes(ownerOnly, ofItemAtPath: folder.path)
        }
    }

    deinit {
        pendingLock.lock()
        scheduledFlushWorkItem?.cancel()
        scheduledFlushWorkItem = nil
        pendingLock.unlock()
    }

    var hasPendingFailedSaves: Bool {
        pendingLock.withLock { !failedIDs.isEmpty }
    }

    var lastSaveError: String? {
        pendingLock.withLock { _lastSaveError }
    }

    /// Reports background save failures on the main actor, so they never pass silently.
    func onWriteFailure(_ handler: @escaping @MainActor @Sendable (String) -> Void) {
        pendingLock.withLock { writeFailureHandler = handler }
    }

    /// Invoked on the main actor when previously failing saves all succeed (or are deleted).
    func onSaveSucceeded(_ handler: @escaping @MainActor @Sendable () -> Void) {
        pendingLock.withLock { saveSucceededHandler = handler }
    }

    /// Invoked on the main actor whenever the store's error state changes (non-nil on failure, nil on recovery).
    func onErrorStateChanged(_ handler: @escaping @MainActor @Sendable (String?) -> Void) {
        pendingLock.withLock { errorStateChangedHandler = handler }
    }

    /// Invoked with every version of a meeting passed to `save`, in order, before it is written.
    func onSave(_ handler: @escaping @MainActor @Sendable (MeetingRecord) -> Void) {
        pendingLock.withLock { saveHandler = handler }
    }

    func loadAll() -> [MeetingRecord] {
        loadAllWithReport().meetings
    }

    func loadAllWithReport() -> LoadReport {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil
            )
        } catch {
            return LoadReport(meetings: [], unreadableFiles: [], directoryError: error.localizedDescription)
        }

        var records: [MeetingRecord] = []
        var unreadable: [URL] = []
        for url in urls where url.pathExtension.lowercased() == "json" {
            do {
                let data = try Data(contentsOf: url)
                let record = try decoder.decode(MeetingRecord.self, from: data)
                records.append(record)
            } catch {
                unreadable.append(url)
            }
        }
        return LoadReport(
            meetings: records.sorted { $0.createdAt > $1.createdAt },
            unreadableFiles: unreadable.sorted { $0.lastPathComponent < $1.lastPathComponent },
            directoryError: nil
        )
    }

    /// Coalesced, off-main-thread save (latest version of each meeting wins, flushed every 0.5 s).
    func save(_ meeting: MeetingRecord) {
        pendingLock.lock()
        pending[meeting.id] = meeting
        let needsSchedule = scheduledFlushWorkItem == nil
        var workItem: DispatchWorkItem?
        if needsSchedule {
            let item = DispatchWorkItem { [weak self] in _ = self?.flush() }
            scheduledFlushWorkItem = item
            workItem = item
        }
        let reportSave = saveHandler
        pendingLock.unlock()
        if let workItem {
            ioQueue.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        }
        if let reportSave {
            if Thread.isMainThread {
                MainActor.assumeIsolated { reportSave(meeting) }
            } else {
                Task { @MainActor in reportSave(meeting) }
            }
        }
    }

    /// Writes all pending meetings synchronously (call before quitting).
    /// Returns any per-meeting write errors that occurred during the flush.
    @discardableResult
    func flushNow() -> [UUID: Error] {
        ioQueue.sync { flush() }
    }

    @discardableResult
    private func flush() -> [UUID: Error] {
        pendingLock.lock()
        scheduledFlushWorkItem?.cancel()
        scheduledFlushWorkItem = nil
        let batch = pending
        pending.removeAll()
        let reportFailure = writeFailureHandler
        let reportSuccess = saveSucceededHandler
        let reportErrorState = errorStateChangedHandler
        pendingLock.unlock()

        guard !batch.isEmpty else { return [:] }

        var failed: [(id: UUID, meeting: MeetingRecord, error: Error)] = []
        var errorsByID: [UUID: Error] = [:]

        for (id, meeting) in batch {
            do {
                try writeMeeting(meeting, to: fileURL(for: id))
            } catch {
                failed.append((id, meeting, error))
                errorsByID[id] = error
            }
        }

        var nextWorkItem: (item: DispatchWorkItem, delay: TimeInterval)?
        var failureMessage: String?
        var didRecover = false

        pendingLock.lock()
        if !failed.isEmpty {
            for entry in failed {
                // Re-enqueue only if a newer version wasn't queued while this flush was running.
                if pending[entry.id] == nil {
                    pending[entry.id] = entry.meeting
                }
                failedIDs.insert(entry.id)
            }
            for id in batch.keys where errorsByID[id] == nil {
                failedIDs.remove(id)
            }
            consecutiveFailures += 1
            let first = failed[0]
            let others = failed.count > 1 ? " and \(failed.count - 1) other recording(s)" : ""
            let message = "Couldn’t save “\(first.meeting.title)”\(others). \(first.error.localizedDescription)"
            _lastSaveError = message
            failureMessage = message

            let delay = min(retryMaxDelay, retryBaseDelay * pow(2.0, Double(max(0, consecutiveFailures - 1))))
            scheduledFlushWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in _ = self?.flush() }
            scheduledFlushWorkItem = item
            nextWorkItem = (item, delay)
        } else {
            failedIDs.removeAll()
            consecutiveFailures = 0
            if _lastSaveError != nil {
                _lastSaveError = nil
                didRecover = true
            }
            if !pending.isEmpty && scheduledFlushWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in _ = self?.flush() }
                scheduledFlushWorkItem = item
                nextWorkItem = (item, 0.5)
            }
        }
        pendingLock.unlock()

        if let nextWorkItem {
            ioQueue.asyncAfter(deadline: .now() + nextWorkItem.delay, execute: nextWorkItem.item)
        }

        if let failureMessage {
            if let reportFailure { Task { @MainActor in reportFailure(failureMessage) } }
            if let reportErrorState { Task { @MainActor in reportErrorState(failureMessage) } }
        } else if didRecover {
            if let reportSuccess { Task { @MainActor in reportSuccess() } }
            if let reportErrorState { Task { @MainActor in reportErrorState(nil) } }
        }

        return errorsByID
    }

    private func writeMeeting(_ meeting: MeetingRecord, to url: URL) throws {
        if meeting.schemaVersion > MeetingRecord.currentSchemaVersion {
            throw MeetingStoreError.newerSchemaVersion(
                fileVersion: meeting.schemaVersion,
                supportedVersion: MeetingRecord.currentSchemaVersion
            )
        }
        if FileManager.default.fileExists(atPath: url.path),
           let existingData = try? Data(contentsOf: url),
           let probe = try? decoder.decode(SchemaProbe.self, from: existingData),
           let existingVersion = probe.schemaVersion,
           existingVersion > MeetingRecord.currentSchemaVersion {
            throw MeetingStoreError.newerSchemaVersion(
                fileVersion: existingVersion,
                supportedVersion: MeetingRecord.currentSchemaVersion
            )
        }
        var toWrite = meeting
        toWrite.schemaVersion = meeting.requiredSchemaVersion
        let data = try encoder.encode(toWrite)
        try data.write(to: url, options: [.atomic])
    }

    /// Moves a meeting's file to Trash (falling back to permanent removal only on volumes where
    /// Trash is unsupported) once any save already in progress has finished, so an older save
    /// can't recreate it. Throws if the file can't be removed; the meeting then still exists.
    func delete(id: UUID) throws {
        try ioQueue.sync {
            let url = fileURL(for: id)
            let files = FileManager.default
            if files.fileExists(atPath: url.path) {
                do {
                    try files.trashItem(at: url, resultingItemURL: nil)
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    // Never written, or already gone.
                } catch let error where Self.isTrashUnsupported(error) {
                    do {
                        try files.removeItem(at: url)
                    } catch CocoaError.fileNoSuchFile {
                        // Already gone.
                    }
                }
            }
            // Only after removal: a failed delete keeps the newest unsaved version queued.
            var clearedError = false
            var reportSuccess: (@MainActor @Sendable () -> Void)?
            var reportErrorState: (@MainActor @Sendable (String?) -> Void)?
            pendingLock.lock()
            pending[id] = nil
            let removedFailed = failedIDs.remove(id) != nil
            if removedFailed && failedIDs.isEmpty && _lastSaveError != nil {
                _lastSaveError = nil
                consecutiveFailures = 0
                clearedError = true
                reportSuccess = saveSucceededHandler
                reportErrorState = errorStateChangedHandler
            }
            pendingLock.unlock()

            if clearedError {
                if let reportSuccess { Task { @MainActor in reportSuccess() } }
                if let reportErrorState { Task { @MainActor in reportErrorState(nil) } }
            }
        }
    }

    private static func isTrashUnsupported(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .featureUnsupported {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOTSUP) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTrashUnsupported(underlying)
        }
        return false
    }

    private func fileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json")
    }
}
