import Foundation
import Testing
@testable import MeetingPony

struct SpeakerRecognitionTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: VoiceProfileStore { VoiceProfileStore(directoryURL: directory) }

    // A unit vector with the requested cosine similarity to voice(1).
    private func voice(_ similarity: Float) -> VoiceEmbedding {
        var values = [Float](repeating: 0, count: 256)
        values[0] = similarity
        values[1] = sqrt(1 - similarity * similarity)
        return VoiceEmbedding(values)!
    }

    private func enrolled() throws -> SpeakerRecognition {
        var library = SpeakerRecognition(store: store)
        library.beginMeeting(UUID())
        let speaker = UUID()
        _ = library.observe(voice(1), speakerID: speaker, label: "Speaker 1")
        try library.remember(speakerID: speaker, label: "Speaker 1", name: " Sarah ")
        return library
    }

    @Test func optInAndSessionBoundaries() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = SpeakerRecognition(store: store)
        let first = UUID()
        library.beginMeeting(UUID())
        #expect(throws: SpeakerRecognition.ProfileError.noSample) {
            try library.remember(speakerID: first, label: "Speaker 1", name: "Sarah")
        }
        let initial = library.observe(voice(1), speakerID: first, label: "Speaker 1")
        #expect(initial == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        try library.remember(speakerID: first, label: "Speaker 1", name: "Sarah")
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o700)
        library.beginMeeting(UUID())
        #expect(!library.hasSample(for: first))
        #expect(library.match(for: first) == nil)
        let second = UUID()
        var reopened = SpeakerRecognition(store: store)
        reopened.beginMeeting(UUID())
        let automatic = reopened.observe(voice(0.85), speakerID: second, label: "Speaker 2")
        #expect(automatic == "Sarah")
        #expect(reopened.match(for: second)?.kind == .automatic)
        #expect(reopened.match(for: second)?.originalLabel == "Speaker 2")
        let duplicate = UUID()
        let claimed = reopened.observe(voice(1), speakerID: duplicate, label: "Speaker 3")
        #expect(claimed == nil)
        #expect(reopened.match(for: duplicate)?.kind == .suggested)
        reopened.dismiss(second)
        let later = reopened.observe(voice(1), speakerID: second, label: "Edited")
        #expect(later == nil)
        #expect(reopened.match(for: second) == nil)
        #expect(try store.load().first?.confirmations == 1)
    }

    @Test func suggestionsOnlyLearnOnConfirmation() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try enrolled()
        let profile = try #require(library.profiles.first)
        library.beginMeeting(UUID())
        let id = UUID()
        let weak = library.observe(voice(0.15), speakerID: id, label: "Speaker 1")
        #expect(weak == nil)
        #expect(library.match(for: id) == nil)
        let possible = library.observe(voice(0.6), speakerID: id, label: "Speaker 1")
        #expect(possible == nil)
        #expect(library.match(for: id)?.kind == .suggested)
        #expect(try store.load() == [profile])
        try library.confirm(speakerID: id, label: "Speaker 1", profileID: profile.id)
        try library.confirm(speakerID: id, label: "Sarah", profileID: profile.id)
        #expect(library.match(for: id)?.kind == .confirmed)
        let updated = try #require(store.load().first)
        #expect(updated.voice.similarity(to: voice(0.6)) > 0.6)
        #expect(updated.confirmations == 2)
    }

    @Test func ambiguityAndManagement() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try enrolled()
        let first = try #require(library.profiles.first)
        // Remembering under a saved name teaches that profile instead of duplicating it.
        let again = UUID()
        _ = library.observe(voice(0.94), speakerID: again, label: "Speaker 3")
        try library.remember(speakerID: again, label: "Speaker 3", name: "sarah")
        #expect(library.profiles.count == 1)
        #expect(library.profiles.first?.confirmations == 2)
        #expect(library.match(for: again) == SpeakerMatch(profileID: first.id, kind: .confirmed, originalLabel: "Speaker 3"))
        let id = UUID()
        _ = library.observe(voice(0.94), speakerID: id, label: "Speaker 2")
        try library.remember(speakerID: id, label: "Speaker 2", name: "Sam")
        let other = try #require(library.profiles.last)
        #expect(throws: SpeakerRecognition.ProfileError.duplicateName) { try library.rename(other.id, to: "SARAH") }
        library.beginMeeting(UUID())
        let uncertain = library.observe(voice(1), speakerID: id, label: "Speaker 1")
        #expect(uncertain == nil)
        #expect(library.match(for: id)?.kind == .suggested)
        try library.rename(first.id, to: "Sara")
        try library.merge(other.id, into: first.id)
        let stored = try store.load()
        #expect(stored.count == 1)
        #expect(stored.first?.name == "Sara")
        #expect(stored.first?.confirmations == 3)
        try library.forget(first.id)
        #expect(library.match(for: id) == nil)
        #expect(try store.load().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func rememberLater() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try enrolled()
        let id = UUID()
        #expect(throws: SpeakerRecognition.ProfileError.noSample) {
            try library.remember(speakerID: id, label: "Speaker 3", name: "Tom")
        }
        #expect(try !library.remember(speakerID: id, label: "Speaker 3", name: "Tom", waitForSample: true))
        #expect(library.pendingName(for: id) == "Tom")
        #expect(try library.rememberPending(id) == nil)
        #expect(try store.load().count == 1)
        // A pending name is a manual edit, so no automatic match replaces it.
        #expect(library.observe(voice(0.2), speakerID: id, label: "Tom") == nil)
        #expect(try library.rememberPending(id) == "Tom")
        #expect(library.pendingName(for: id) == nil)
        #expect(try store.load().map(\.name) == ["Sarah", "Tom"])
        let tom = try #require(library.profile(named: "tom"))
        #expect(library.match(for: id) == SpeakerMatch(profileID: tom.id, kind: .confirmed, originalLabel: "Speaker 3"))

        let renamed = UUID()
        try library.remember(speakerID: renamed, label: "Speaker 4", name: "Bo", waitForSample: true)
        library.dismiss(renamed)
        #expect(library.pendingName(for: renamed) == nil)
        let silent = UUID()
        try library.remember(speakerID: silent, label: "Speaker 5", name: "Ann", waitForSample: true)
        #expect(library.endCapture() == ["Ann"])
        #expect(library.endCapture().isEmpty)
        _ = library.observe(voice(0.3), speakerID: silent, label: "Ann")
        #expect(try library.rememberPending(silent) == nil)
        #expect(library.profiles.count == 2)
    }

    @Test func malformedAndUnavailableStorage() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(VoiceEmbedding([0.1, 0.2]) == nil)
        #expect(VoiceEmbedding(Array(repeating: Float.nan, count: 256)) == nil)
        #expect(VoiceEmbedding(Array(repeating: 0, count: 256)) == nil)
        var library = try enrolled()
        let url = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let corrupt = Data("unreadable".utf8)
        try corrupt.write(to: url)
        var reopened = SpeakerRecognition(store: store)
        #expect(reopened.loadError != nil)
        let speaker = UUID()
        reopened.beginMeeting(UUID())
        _ = reopened.observe(voice(1), speakerID: speaker, label: "Speaker 1")
        #expect(throws: SpeakerRecognition.ProfileError.unreadable) {
            try reopened.remember(speakerID: speaker, label: "Speaker 1", name: "Someone")
        }
        #expect(try Data(contentsOf: url) == corrupt)
        try FileManager.default.removeItem(at: directory)
        try corrupt.write(to: directory)
        let id = try #require(library.profiles.first?.id)
        #expect(throws: (any Error).self) { try library.rename(id, to: "Changed") }
        #expect(library.profile(id)?.name == "Sarah")
    }

    @Test func rememberingOverUnconfirmedMatchAndPendingSavedProfile() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var library = try enrolled()
        let sarah = try #require(library.profiles.first)

        // New recording: a different person triggers a suggested match for Sarah.
        // Remembering them under their own name replaces the suggestion with a new profile.
        library.beginMeeting(UUID())
        let carolID = UUID()
        #expect(library.observe(voice(0.6), speakerID: carolID, label: "Speaker 1") == nil)
        #expect(library.match(for: carolID)?.kind == .suggested)
        try library.remember(speakerID: carolID, label: "Speaker 1", name: "Carol")
        let carol = try #require(library.profile(named: "Carol"))
        #expect(library.profiles.count == 2)
        #expect(library.match(for: carolID) == SpeakerMatch(profileID: carol.id, kind: .confirmed, originalLabel: "Speaker 1"))

        // Naming a speaker live with an existing saved profile before a sample arrives
        // confirms and updates that profile once clear speech arrives.
        let pendingSarahID = UUID()
        #expect(try !library.remember(speakerID: pendingSarahID, label: "Speaker 2", name: "Sarah", waitForSample: true))
        #expect(library.pendingName(for: pendingSarahID) == "Sarah")
        _ = library.observe(voice(0.85), speakerID: pendingSarahID, label: "Sarah")
        #expect(try library.rememberPending(pendingSarahID) == "Sarah")
        #expect(library.profiles.count == 2)
        #expect(library.profile(sarah.id)?.confirmations == 2)
        #expect(library.match(for: pendingSarahID) == SpeakerMatch(profileID: sarah.id, kind: .confirmed, originalLabel: "Speaker 2"))
    }

    @Test func placeholderNamesAndArchivedSpeakerAssignment() throws {
        #expect(SpeakerEditor.isPlaceholderName("Speaker 1"))
        #expect(SpeakerEditor.isPlaceholderName("room speaker 2"))
        #expect(SpeakerEditor.isPlaceholderName("You (Mic)"))
        #expect(!SpeakerEditor.isPlaceholderName("Sarah"))
        #expect(!SpeakerEditor.isPlaceholderName("You"))
    }

    @MainActor
    @Test func assignSavedSpeakerRenamesAndLinksArchivedSpeakerWithoutRetraining() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let meetingStore = MeetingStore(directoryURL: directory)
        let sarah = RememberedSpeaker(id: UUID(), name: "Sarah", voice: voice(1), confirmations: 1)
        try meetingStore.voiceProfileStore.save([sarah])
        let speaker = SpeakerProfile(label: "Speaker 1", colorHex: SpeakerProfile.palette[0])
        let turn = TranscriptSegment(speakerId: speaker.id, text: "Hello team", startTime: 0, endTime: 2)
        let archived = MeetingRecord(title: "Earlier Call", speakers: [speaker], segments: [turn])
        meetingStore.save(archived)
        meetingStore.flushNow()

        let controller = MeetingController(store: meetingStore)
        controller.assignSavedSpeaker(meetingID: archived.id, speakerID: speaker.id, to: sarah.id)
        meetingStore.flushNow()

        let updated = try #require(controller.selectedMeeting?.speaker(for: speaker.id))
        #expect(updated.label == "Sarah")
        #expect(updated.profileLink == .linked(sarah.id))
        #expect(controller.recognition.profile(sarah.id)?.confirmations == 1)
        #expect(controller.speakerHistory.recordings(for: sarah.id).map(\.id) == [archived.id])
    }
}
