import Foundation

/// Stored separately from meeting JSON. The directory also protects temporary
/// files created during atomic writes. No audio or meeting identifiers are saved.
struct VoiceProfileStore {
    let directoryURL: URL
    private var fileURL: URL { directoryURL.appendingPathComponent("wespeaker-v1.plist") }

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

    func save(_ profiles: [RememberedSpeaker]) throws {
        let files = FileManager.default
        if profiles.isEmpty {
            try files.removeItem(at: fileURL)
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
