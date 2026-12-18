import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

/// Opt in because the first run can download the on-device speech and diarization models.
@MainActor
struct VoicePipelineTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func recognizesDifferentSpeechAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let demo = try #require(AudioFileStreamer.bundledDemoCallURL())
        let file = try AVAudioFile(forReading: demo)
        // The bundled call has seven turns. Use entirely different sentences for
        // enrollment and recognition, with a different first speaker in each file.
        let firstURL = try clip(file, from: 0, to: 36, at: directory.appendingPathComponent("first.wav"))
        let secondURL = try clip(file, from: 46.9, to: 71, at: directory.appendingPathComponent("second.wav"))
        let store = MeetingStore(directoryURL: directory.appendingPathComponent("meetings"))
        let first = MeetingController(store: store)
        let enrollment = try await transcribe(firstURL, using: first)
        let samantha = try #require(enrollment.segments.first?.speakerId)
        let daniel = try #require(enrollment.segments.first(where: { $0.startTime > 9 && $0.startTime < 20 })?.speakerId)
        #expect(samantha != daniel)
        #expect(first.recognition.profiles.isEmpty)
        try first.saveSpeaker(meetingID: enrollment.id, speakerID: samantha, name: "Samantha", remember: true)
        try first.saveSpeaker(meetingID: enrollment.id, speakerID: daniel, name: "Daniel", remember: true)
        store.flushNow()

        let second = MeetingController(store: store)
        #expect(!second.recognition.hasSample(for: samantha))
        let recording = try await transcribe(secondURL, using: second)
        let newDaniel = try #require(recording.segments.first?.speakerId)
        let newSamantha = try #require(recording.segments.last?.speakerId)
        #expect(newDaniel != daniel)
        #expect(recording.speaker(for: newDaniel)?.label == "Daniel")
        #expect(recording.speaker(for: newSamantha)?.label == "Samantha")
        let unknown = try #require(recording.segments.first(where: { $0.startTime > 7 && $0.startTime < 16 })?.speakerId)
        #expect(second.recognition.hasSample(for: unknown))
        #expect(second.recognition.match(for: unknown) == nil)
        #expect(second.recognition.profiles.allSatisfy { $0.confirmations == 1 })
        store.flushNow()
        let profile = try #require(second.recognition.match(for: newSamantha)?.profileID)
        let savedHistory = SpeakerHistory(meetings: store.loadAll())
        #expect(Set(savedHistory.recordings(for: profile).map(\.id)) == [enrollment.id, recording.id])
        #expect(savedHistory.recordings(for: profile).flatMap(\.turns).allSatisfy {
            $0.speakerId == samantha || $0.speakerId == newSamantha
        })
        second.rejectSpeakerMatch(meetingID: recording.id, speakerID: newDaniel)
        #expect(second.selectedMeeting?.speaker(for: newDaniel)?.label != "Daniel")
        #expect(second.selectedMeeting?.speaker(for: newDaniel)?.profileLink == .unlinked)
        try second.confirmSpeaker(meetingID: recording.id, speakerID: newSamantha, profileID: profile)
        #expect(second.recognition.profile(profile)?.confirmations == 2)
        try second.forgetProfile(profile)
        #expect(second.recognition.match(for: newSamantha) == nil)
        #expect(second.selectedMeeting?.speaker(for: newSamantha)?.label == "Samantha")
        store.flushNow()
        #expect(store.loadAll().count == 2)
        #expect(try store.voiceProfileStore.load().map(\.name) == ["Daniel"])
        let data = try JSONEncoder().encode(second.selectedMeeting)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("\"voice\":"))
        #expect(!json.contains(profile.uuidString))
        _ = second.deleteMeeting(id: recording.id)
        #expect(!second.recognition.hasSample(for: newSamantha))
    }

    /// Naming a speaker live, before enough speech was heard, saves their voice once it is.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func remembersSpeakerNamedBeforeSample() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        var oldSpeaker = SpeakerProfile(label: "Samantha", colorHex: SpeakerProfile.palette[0])
        oldSpeaker.profileLink = nil
        let old = MeetingRecord(speakers: [oldSpeaker], segments: [
            TranscriptSegment(speakerId: oldSpeaker.id, text: "From last week", startTime: 0, endTime: 2)
        ])
        store.save(old)
        store.flushNow()
        let controller = MeetingController(store: store)
        controller.playDemoAudioOutLoud = false
        controller.demoSpeed = 1
        controller.startLiveDemoCall()
        var deadline = Date().addingTimeInterval(30)
        var speaker: SpeakerProfile?
        while speaker == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            speaker = controller.selectedMeeting?.speakers.first
        }
        let first = try #require(speaker)
        let meetingID = try #require(controller.activeMeetingID)
        try #require(!controller.recognition.hasSample(for: first.id))
        try controller.saveSpeaker(meetingID: meetingID, speakerID: first.id, name: "Samantha", remember: true)
        #expect(controller.recognition.pendingName(for: first.id) == "Samantha")
        #expect(controller.selectedMeeting?.speaker(for: first.id)?.label == "Samantha")
        deadline = Date().addingTimeInterval(30)
        while controller.recognition.profiles.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        controller.stopRecording()
        while controller.phase.isBusy { try await Task.sleep(for: .milliseconds(100)) }
        #expect(controller.recognition.profiles.map(\.name) == ["Samantha"])
        #expect(controller.recognition.match(for: first.id)?.kind == .confirmed)
        let profileID = try #require(controller.recognition.profiles.first?.id)
        #expect(controller.selectedMeeting?.speaker(for: first.id)?.profileLink == .linked(profileID))
        let previous = controller.speakerHistory.recordings(for: profileID).first { $0.id == old.id }
        #expect(previous?.nameOnlySpeakers.first?.id == oldSpeaker.id)
        #expect(controller.errorBanner == nil)
    }

    /// An import reads the file faster than real time, and the speaker model keeps 15 minutes of
    /// results. Read too far ahead, a long file's first sentences found theirs gone and all went to
    /// one speaker: the first 8 minutes of this 23.7-minute file did.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func longImportKeepsSpeakersApartFromTheStart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The three-speaker demo call, 20 times over.
        let demo = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        let call = try #require(AVAudioPCMBuffer(pcmFormat: demo.processingFormat, frameCapacity: AVAudioFrameCount(demo.length)))
        try demo.read(into: call)
        let url = directory.appendingPathComponent("long.wav")
        do {
            let output = try AVAudioFile(forWriting: url, settings: demo.fileFormat.settings)
            for _ in 0..<20 { try output.write(from: call) }
        }
        let controller = MeetingController(store: MeetingStore(directoryURL: directory.appendingPathComponent("meetings")))
        let meeting = try await transcribe(url, using: controller)
        // Every repetition is the same audio, so who speaks when should match the last repetition,
        // whose speaker activity is still held when it is attributed.
        let period = Double(demo.length) / demo.processingFormat.sampleRate
        func speaker(at time: TimeInterval) -> UUID? {
            meeting.segments.last { $0.startTime <= time && time < $0.endTime }?.speakerId
        }
        func agreement(of repetition: Int, with reference: Int) -> Double {
            var same = 0, compared = 0
            for offset in stride(from: 0.0, to: period, by: 0.1) {
                guard let a = speaker(at: Double(repetition) * period + offset),
                      let b = speaker(at: Double(reference) * period + offset) else { continue }
                compared += 1
                if a == b { same += 1 }
            }
            return compared > 0 ? Double(same) / Double(compared) : 0
        }
        // Without a read-ahead limit, minutes 3.6 to 8.3 agreed 39 to 76 %, the rest 97 % or more.
        for repetition in 0..<19 {
            let share = agreement(of: repetition, with: 19)
            #expect(share >= 0.8, "repetition \(repetition) agrees \(Int(share * 100)) %")
        }
    }

    private func clip(_ file: AVAudioFile, from: Double, to: Double, at url: URL) throws -> URL {
        let rate = file.processingFormat.sampleRate
        file.framePosition = AVAudioFramePosition(from * rate)
        let count = AVAudioFrameCount(min(file.length, AVAudioFramePosition(to * rate)) - file.framePosition)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
        try file.read(into: buffer, frameCount: count)
        let output = try AVAudioFile(forWriting: url, settings: file.fileFormat.settings)
        try output.write(from: buffer)
        return url
    }

    private func transcribe(_ file: URL, using controller: MeetingController) async throws -> MeetingRecord {
        controller.importAudioFile(at: file)
        let deadline = Date().addingTimeInterval(120)
        while controller.phase.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(controller.phase == .idle)
        try #require(controller.errorBanner == nil)
        return try #require(controller.selectedMeeting)
    }
}
