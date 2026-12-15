import Foundation

/// Persists meeting records as JSON files inside ~/Library/Application Support/MeetingPony/meetings/
final class MeetingStore: @unchecked Sendable {
    private let directoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.meetingpony.store", qos: .utility)
    private let pendingLock = NSLock()
    private var pending: [UUID: MeetingRecord] = [:]
    private var flushScheduled = false
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    let voiceProfileStore: VoiceProfileStore

    init(directoryURL: URL? = nil) {
        let profileRoot: URL
        if let directoryURL {
            self.directoryURL = directoryURL
            profileRoot = directoryURL
        } else if let envDir = ProcessInfo.processInfo.environment["MEETINGPONY_STORE_DIR"], !envDir.isEmpty {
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

        try? FileManager.default.createDirectory(at: self.directoryURL, withIntermediateDirectories: true)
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
        pendingLock.unlock()
        for (id, meeting) in batch {
            guard let data = try? encoder.encode(meeting) else { continue }
            try? data.write(to: fileURL(for: id), options: [.atomic])
        }
    }

    func delete(id: UUID) {
        pendingLock.lock()
        pending[id] = nil
        pendingLock.unlock()
        let url = fileURL(for: id)
        try? FileManager.default.removeItem(at: url)
    }

    private func fileURL(for id: UUID) -> URL {
        directoryURL.appendingPathComponent("\(id.uuidString).json")
    }
}
