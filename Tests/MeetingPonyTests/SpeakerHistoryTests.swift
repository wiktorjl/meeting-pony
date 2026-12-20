import Foundation
import Testing
@testable import MeetingPony

struct SpeakerHistoryTests {
    private func speaker(_ name: String, link: SpeakerLink? = .unlinked) -> SpeakerProfile {
        var speaker = SpeakerProfile(label: name, colorHex: SpeakerProfile.palette[0])
        speaker.profileLink = link
        return speaker
    }

    private func turn(_ speaker: SpeakerProfile, _ text: String, at seconds: TimeInterval) -> TranscriptSegment {
        TranscriptSegment(speakerId: speaker.id, text: text, startTime: seconds, endTime: seconds + 2,
                          timestamp: Date(timeIntervalSince1970: seconds))
    }

    private func profile(_ name: String) -> RememberedSpeaker {
        RememberedSpeaker(id: UUID(), name: name, voice: VoiceEmbedding(Array(repeating: 1, count: 256))!, confirmations: 1)
    }

    @Test func groupsByIdentityAndSearchesJustThatSpeakersTurns() {
        let id = UUID()
        let other = UUID()
        let one = speaker("Lee", link: .linked(id))
        let two = speaker("L. Li", link: .linked(id))
        let namesake = speaker("Lee", link: .linked(other))
        let local = speaker("Lee")
        let intro = turn(one, "Meet in the café", at: 8)
        let followup = turn(two, "Bring the draft", at: 12)
        let earlier = MeetingRecord(title: "Planning", createdAt: Date(timeIntervalSince1970: 5),
                                    speakers: [one, two, namesake, local], segments: [
                                        followup, turn(namesake, "Private", at: 7), intro, turn(local, "Other", at: 9)
                                    ])
        let later = MeetingRecord(title: "Review", createdAt: Date(timeIntervalSince1970: 10),
                                  speakers: [two], segments: [turn(two, "Ready", at: 2)])
        let empty = MeetingRecord(speakers: [one])
        let history = SpeakerHistory(meetings: [earlier, empty, later])
        #expect(history.recordings(for: id).map(\.id) == [later.id, earlier.id])
        #expect(history.recordings(for: id).last?.turns == [intro, followup])
        #expect(history.recordings(for: id, matching: " CAFE ").first?.turns == [intro])
        #expect(history.recordings(for: id, matching: "planning").first?.turns == [intro, followup])
        #expect(history.recordings(for: id, matching: "Private").isEmpty)
        #expect(history.recordings(for: other).first?.turns.map(\.text) == ["Private"])
    }

    @Test func oldNamesAreReviewableButExplicitUnlinksAndPlaceholdersStayOut() throws {
        let alex = profile("Alex")
        let sam = profile("Sam")
        let profiles = [alex, sam, profile("Speaker 1"), profile("Room Speaker 2"), profile("You (Mic)")]
        let old = speaker("  ALEX ", link: nil)
        let legacy = MeetingRecord(speakers: [
            old, speaker("Sam", link: nil), speaker("sam", link: nil),
            speaker("Speaker 1", link: nil), speaker("Room Speaker 2", link: nil), speaker("You (Mic)", link: nil)
        ], segments: [turn(old, "Check the schedule", at: 8)])
        let data = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: data, as: UTF8.self).contains("profileLink"))
        var decoded = try JSONDecoder().decode(MeetingRecord.self, from: data)
        decoded.resolveLegacySpeakers(profiles: profiles)
        #expect(decoded.speakers[0].profileLink == .nameOnly(alex.id))
        #expect(decoded.speakers.dropFirst().allSatisfy { $0.profileLink == .unlinked })
        let history = SpeakerHistory(meetings: [decoded])
        #expect(history.recordings(for: alex.id).first?.nameOnlySpeakers.map(\.id) == [old.id])
        decoded.speakers[0].profileLink = .unlinked
        var excluded = try JSONDecoder().decode(MeetingRecord.self, from: JSONEncoder().encode(decoded))
        excluded.resolveLegacySpeakers(profiles: profiles)
        #expect(SpeakerHistory(meetings: [excluded]).recordings(for: alex.id).isEmpty)
        #expect(excluded.exportMarkdown() == legacy.exportMarkdown())
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func editsTransfersAndDeletesSurviveReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let original = profile("Ash")
        let merged = profile("Ashley")
        try store.voiceProfileStore.save([original, merged])
        let ash = speaker("Ash", link: nil)
        let someone = speaker("Speaker 2")
        let line = turn(ash, "First", at: 2)
        let reply = turn(someone, "Second", at: 4)
        let meeting = MeetingRecord(speakers: [ash, someone], segments: [line, reply])
        store.save(meeting)
        store.flushNow()
        let controller = MeetingController(store: store)
        try controller.renameProfile(original.id, to: "Ash Smith")
        store.flushNow()
        let reopened = MeetingController(store: store)
        #expect(reopened.selectedMeeting?.speaker(for: ash.id)?.profileLink == .nameOnly(original.id))
        reopened.linkSpeaker(meetingID: meeting.id, speakerID: ash.id, to: original.id)
        reopened.linkSpeaker(meetingID: meeting.id, speakerID: someone.id, to: merged.id)
        #expect(reopened.recognition.profile(original.id)?.confirmations == 1)
        try reopened.mergeProfile(original.id, into: merged.id)
        store.flushNow()
        #expect(SpeakerHistory(meetings: store.loadAll()).recordings(for: merged.id).first?.turns == [line, reply])
        #expect(reopened.selectedMeeting?.formattedTranscriptText() == meeting.formattedTranscriptText())
        reopened.linkSpeaker(meetingID: meeting.id, speakerID: someone.id, to: nil)
        reopened.reassignSegment(meetingID: meeting.id, segmentID: line.id, newSpeakerID: someone.id)
        #expect(reopened.speakerHistory.recordings(for: merged.id).isEmpty)
        reopened.linkSpeaker(meetingID: meeting.id, speakerID: someone.id, to: merged.id)
        let removed = try #require(reopened.deleteMeeting(id: meeting.id))
        #expect(reopened.speakerHistory.recordings(for: merged.id).isEmpty)
        reopened.restoreMeeting(removed)
        #expect(reopened.speakerHistory.recordings(for: merged.id).first?.turns.map(\.id) == [line.id, reply.id])
        try reopened.forgetProfile(merged.id)
        store.flushNow()
        #expect(store.loadAll().first?.speakers.allSatisfy { $0.profileLink == .unlinked } == true)
    }
}
