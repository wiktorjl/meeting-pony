import Foundation

/// Stored separately from meeting JSON. The directory also protects temporary
/// files created during atomic writes. No audio or meeting identifiers are saved.
struct VoiceProfileStore {
    let directoryURL: URL
    private var fileURL: URL { directoryURL.appendingPathComponent("wespeaker-v1.plist") }

    /// Non-nil when the voice library on disk exists but cannot be read or validated.
    var loadError: String? {
        do {
            _ = try load()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// True when the saved voice library file is unreadable or corrupt.
    var isCorrupt: Bool {
        loadError != nil
    }

    func load() throws -> [RememberedSpeaker] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let profiles = try PropertyListDecoder().decode([RememberedSpeaker].self, from: data)
        guard Set(profiles.map(\.id)).count == profiles.count,
              profiles.allSatisfy({ !$0.name.isEmpty && $0.confirmations > 0 && $0.confirmations <= Int32.max })
        else { throw CocoaError(.fileReadCorruptFile) }
        return profiles
    }

    /// Moves an unreadable voice library file aside (e.g., `wespeaker-v1.corrupt-<timestamp>.plist`)
    /// so voice features can start fresh without destroying the original file.
    /// Returns the quarantined file URL, or `nil` if no corrupt library file exists.
    @discardableResult
    func quarantineCorruptLibrary() throws -> URL? {
        let files = FileManager.default
        guard files.fileExists(atPath: fileURL.path) else { return nil }
        guard isCorrupt else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        var backupURL = directoryURL.appendingPathComponent("wespeaker-v1.corrupt-\(stamp).plist")
        if files.fileExists(atPath: backupURL.path) {
            backupURL = directoryURL.appendingPathComponent("wespeaker-v1.corrupt-\(stamp)-\(UUID().uuidString.prefix(8)).plist")
        }
        try files.moveItem(at: fileURL, to: backupURL)
        return backupURL
    }

    func save(_ profiles: [RememberedSpeaker]) throws {
        let files = FileManager.default
        if profiles.isEmpty {
            do {
                try files.removeItem(at: fileURL)
            } catch CocoaError.fileNoSuchFile {
                // Already absent.
            }
            return
        }
        try files.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var folder = directoryURL
        var metadata = URLResourceValues()
        metadata.isExcludedFromBackup = true
        try? folder.setResourceValues(metadata)
        let data = try PropertyListEncoder().encode(profiles)
        try data.write(to: fileURL, options: .atomic)
    }
}
