import Foundation

/// Persists meeting records as JSON files inside ~/Library/Application Support/MeetingPony/meetings/
final class MeetingStore: @unchecked Sendable {
    private let directoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.meetingpony.store", qos: .utility)
    private let pendingLock = NSLock()
    private var pending: [UUID: MeetingRecord] = [:]
    private var flushScheduled = false
    private var writeFailureHandler: (@MainActor @Sendable (String) -> Void)?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    let voiceProfileStore: VoiceProfileStore

    init(directoryURL: URL? = nil) {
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

    /// Reports background save failures on the main actor, so they never pass silently.
    func onWriteFailure(_ handler: @escaping @MainActor @Sendable (String) -> Void) {
        pendingLock.lock()
        writeFailureHandler = handler
        pendingLock.unlock()
    }

    func loadAll() -> [MeetingRecord] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }

        var records: [MeetingRecord] = []
        for url in urls where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let record = try? decoder.decode(MeetingRecord.self, from: data) {
                records.append(record)
            }
        }
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    /// Coalesced, off-main-thread save (latest version of each meeting wins, flushed every 0.5 s).
    func save(_ meeting: MeetingRecord) {
        pendingLock.lock()
        pending[meeting.id] = meeting
        let needsSchedule = !flushScheduled
        flushScheduled = true
        pendingLock.unlock()
        if needsSchedule {
            ioQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.flush() }
        }
    }

    /// Writes all pending meetings synchronously (call before quitting).
    func flushNow() {
        ioQueue.sync { flush() }
    }

    private func flush() {
        pendingLock.lock()
        let batch = pending
        pending.removeAll()
        flushScheduled = false
        let report = writeFailureHandler
        pendingLock.unlock()
        var failed: [(title: String, error: Error)] = []
        for (id, meeting) in batch {
            do {
                let data = try encoder.encode(meeting)
                try data.write(to: fileURL(for: id), options: [.atomic])
            } catch {
                failed.append((meeting.title, error))
            }
        }
        if let first = failed.first, let report {
            let others = failed.count > 1 ? " and \(failed.count - 1) other recording(s)" : ""
            let message = "Couldn’t save “\(first.title)”\(others). \(first.error.localizedDescription)"
            Task { @MainActor in report(message) }
        }
    }

    /// Deletes a meeting's file once any save already in progress has finished, so an older
    /// save can't recreate it. Throws if the file can't be removed; the meeting then still exists.
    func delete(id: UUID) throws {
        try ioQueue.sync {
            do {
                try FileManager.default.removeItem(at: fileURL(for: id))
            } catch CocoaError.fileNoSuchFile {
                // Never written, or already gone.
            }
            // Only after removal: a failed delete keeps the newest unsaved version queued.
            pendingLock.lock()
            pending[id] = nil
            pendingLock.unlock()
        }
    }

    private func fileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json")
    }
}
