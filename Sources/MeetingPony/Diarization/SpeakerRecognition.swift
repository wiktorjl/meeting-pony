import Foundation

/// Only normalized WeSpeaker vectors can enter the profile library. The diarizer's
/// fallback MFCC features and its meeting-local speaker IDs are not interchangeable with these.
struct VoiceEmbedding: Codable, Equatable, Sendable {
    private let values: [Float]

    init?(_ vector: [Float]) {
        guard vector.count == 256 else { return nil }
        let norm = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 1e-6 else { return nil }
        values = vector.map { $0 / norm }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let vector = Self(try container.decode([Float].self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid WeSpeaker voiceprint.")
        }
        self = vector
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }

    func similarity(to other: Self) -> Float {
        zip(values, other.values).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }

    func combined(with other: Self, weight: Float) -> Self {
        Self(zip(values, other.values).map { $0 * (1 - weight) + $1 * weight }) ?? self
    }
}

struct RememberedSpeaker: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var voice: VoiceEmbedding
    var confirmations: Int

    mutating func learn(_ sample: VoiceEmbedding, count: Int = 1) {
        // Keep recent, explicitly confirmed examples useful even for long-lived profiles.
        let weight = Float(count) / Float(min(confirmations, 10) + count)
        voice = voice.combined(with: sample, weight: weight)
        confirmations += count
    }
}

struct SpeakerMatch: Equatable {
    enum Kind { case suggested, automatic, confirmed }
    let profileID: UUID
    let kind: Kind
    let originalLabel: String
}

/// A saved library plus transient evidence for the current or most recently finished
/// recording. Only explicit enrollment, confirmation and profile edits write to disk.
struct SpeakerRecognition {
    private let store: VoiceProfileStore
    private(set) var profiles: [RememberedSpeaker] = []
    private(set) var loadError: String?
    private(set) var meetingID: UUID?
    private var samples: [UUID: VoiceEmbedding] = [:]
    private var matches: [UUID: SpeakerMatch] = [:]
    private var manuallyEdited: Set<UUID> = []
    /// Names given during a live recording before enough clear speech was heard.
    private var pending: [UUID: (label: String, name: String)] = [:]

    init(store: VoiceProfileStore) {
        self.store = store
        do {
            profiles = try store.load()
        } catch {
            // Never replace an unreadable library with an empty one.
            loadError = "Couldn’t read saved speaker profiles. \(error.localizedDescription)"
        }
    }

    mutating func beginMeeting(_ id: UUID?) {
        meetingID = id
        samples.removeAll()
        matches.removeAll()
        manuallyEdited.removeAll()
        pending.removeAll()
    }

    /// Returns the names that never received a usable sample. Call once capture has stopped.
    mutating func endCapture() -> [String] {
        defer { pending.removeAll() }
        return pending.values.map(\.name).sorted()
    }

    func pendingName(for speakerID: UUID) -> String? { pending[speakerID]?.name }
    func profile(named name: String) -> RememberedSpeaker? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return profiles.first { $0.name.localizedCaseInsensitiveCompare(cleaned) == .orderedSame }
    }

    func hasSample(for speakerID: UUID) -> Bool { samples[speakerID] != nil }
    func match(for speakerID: UUID) -> SpeakerMatch? { matches[speakerID] }
    func profile(_ id: UUID) -> RememberedSpeaker? { profiles.first { $0.id == id } }

    /// Returns a label only for a clear, unclaimed match. Keep suggestions out of
    /// transcript text, exports and AI prompts until the user accepts them.
    mutating func observe(_ sample: VoiceEmbedding, speakerID: UUID, label: String) -> String? {
        guard meetingID != nil else { return nil }
        samples[speakerID] = sample
        guard !manuallyEdited.contains(speakerID) else { return nil }

        let previous = matches.removeValue(forKey: speakerID)
        let original = previous?.originalLabel ?? label
        let restore = previous?.kind == .automatic ? original : nil
        let ranked = profiles.map { ($0, $0.voice.similarity(to: sample)) }.sorted { $0.1 > $1.1 }
        guard let (best, score) = ranked.first, score >= 0.48 else { return restore }
        let margin = score - (ranked.dropFirst().first?.1 ?? -1)
        guard margin >= 0.03 else { return restore }
        // A second slot (including the mic) must never silently take the same identity.
        let taken = matches.values.contains { $0.profileID == best.id && $0.kind != .suggested }
        let verified = previous?.kind == .automatic && previous?.profileID == best.id
        // Hysteresis avoids flicker. Contradictory evidence demotes an automatic match to review.
        let automatic = !taken && (verified ? score >= 0.58 && margin >= 0.06
            : previous?.kind != .automatic && score >= 0.70 && margin >= 0.10)
        matches[speakerID] = SpeakerMatch(profileID: best.id, kind: automatic ? .automatic : .suggested, originalLabel: original)
        return automatic ? (best.name == label ? nil : best.name) : restore
    }

    /// A correction, including a simple meeting-only rename, wins over later predictions.
    mutating func dismiss(_ speakerID: UUID) {
        matches[speakerID] = nil
        pending[speakerID] = nil
        manuallyEdited.insert(speakerID)
    }

    /// Saves this speaker's voice under `name`. A name that is already saved adds the sample
    /// to that profile. With `waitForSample`, a speaker without a sample yet is remembered as
    /// soon as one arrives (see `rememberPending`); returns false in that case.
    @discardableResult
    mutating func remember(speakerID: UUID, label: String, name: String, waitForSample: Bool = false) throws -> Bool {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw ProfileError.emptyName }
        guard loadError == nil else { throw ProfileError.unreadable }
        guard let sample = samples[speakerID] else {
            guard waitForSample else { throw ProfileError.noSample }
            pending[speakerID] = (pending[speakerID]?.label ?? label, cleaned)
            matches[speakerID] = nil
            manuallyEdited.insert(speakerID)
            return false
        }
        pending[speakerID] = nil
        if let existing = profile(named: cleaned) {
            try confirm(speakerID: speakerID, label: label, profileID: existing.id)
        } else {
            let profile = RememberedSpeaker(id: UUID(), name: cleaned, voice: sample, confirmations: 1)
            try save(profiles + [profile])
            markConfirmed(speakerID, as: profile.id, label: label)
        }
        return true
    }

    /// Completes a name given before the speaker's first sample. Returns the saved name.
    mutating func rememberPending(_ speakerID: UUID) throws -> String? {
        guard let request = pending[speakerID], samples[speakerID] != nil else { return nil }
        do {
            try remember(speakerID: speakerID, label: request.label, name: request.name)
        } catch {
            pending[speakerID] = nil
            throw error
        }
        return request.name
    }

    mutating func confirm(speakerID: UUID, label: String, profileID: UUID) throws {
        guard let sample = samples[speakerID] else { throw ProfileError.noSample }
        guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { throw ProfileError.missing }
        if let match = matches[speakerID], match.profileID == profileID, match.kind == .confirmed { return }
        var updated = profiles
        updated[index].learn(sample)
        try save(updated)
        markConfirmed(speakerID, as: profileID, label: label)
    }

    private mutating func markConfirmed(_ speakerID: UUID, as profileID: UUID, label: String) {
        let original = matches[speakerID]?.originalLabel ?? label
        matches[speakerID] = SpeakerMatch(profileID: profileID, kind: .confirmed, originalLabel: original)
        manuallyEdited.insert(speakerID)
    }

    mutating func rename(_ id: UUID, to name: String) throws {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw ProfileError.missing }
        var updated = profiles
        updated[index].name = try checkedName(name, except: id)
        try save(updated)
    }

    mutating func merge(_ id: UUID, into targetID: UUID) throws {
        guard id != targetID, let source = profile(id),
              let index = profiles.firstIndex(where: { $0.id == targetID }) else { throw ProfileError.missing }
        var updated = profiles
        updated[index].learn(source.voice, count: source.confirmations)
        updated.removeAll { $0.id == id }
        try save(updated)
        for (speakerID, match) in matches where match.profileID == id {
            matches[speakerID] = SpeakerMatch(profileID: targetID, kind: match.kind, originalLabel: match.originalLabel)
        }
    }

    mutating func forget(_ id: UUID) throws {
        guard profile(id) != nil else { throw ProfileError.missing }
        try save(profiles.filter { $0.id != id })
        for (speakerID, match) in matches where match.profileID == id {
            dismiss(speakerID)
        }
    }

    private func checkedName(_ name: String, except id: UUID? = nil) throws -> String {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw ProfileError.emptyName }
        guard !profiles.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(cleaned) == .orderedSame })
        else { throw ProfileError.duplicateName }
        return cleaned
    }

    private mutating func save(_ updated: [RememberedSpeaker]) throws {
        guard loadError == nil else { throw ProfileError.unreadable }
        try store.save(updated)
        profiles = updated
    }

    enum ProfileError: LocalizedError {
        case emptyName, duplicateName, missing, noSample, unreadable

        var errorDescription: String? {
            switch self {
            case .emptyName: return "Enter a speaker name."
            case .duplicateName: return "That name is already saved. Choose the existing profile or enter a different name."
            case .missing: return "This speaker profile is no longer available."
            case .noSample: return "There isn’t enough clear speech to remember this voice."
            case .unreadable: return "The speaker profile library couldn’t be read. Your saved data is unchanged."
            }
        }
    }
}
