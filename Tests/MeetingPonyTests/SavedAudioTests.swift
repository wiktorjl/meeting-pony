import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

struct SavedAudioTests {
    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SavedAudio-\(UUID().uuidString)", isDirectory: true)
    }

    private func buffer(seconds: Double, level: Float) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let count = AVAudioFrameCount(seconds * 16_000)
        let result = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        result.frameLength = count
        let samples = try #require(result.floatChannelData?[0])
        // A tone, because the encoder discards a constant.
        for i in 0..<Int(count) { samples[i] = level * sin(Float(i) * 2 * .pi * 440 / 16_000) }
        return result
    }

    private func samples(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let output = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: output)
        return Array(UnsafeBufferPointer(start: output.floatChannelData?[0], count: Int(output.frameLength)))
    }

    private func loudness(_ samples: [Float], _ from: Double, _ to: Double) -> Float {
        let part = samples[Int(from * 16_000)..<min(samples.count, Int(to * 16_000))]
        return (part.reduce(0) { $0 + $1 * $1 } / Float(max(1, part.count))).squareRoot()
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition())
    }

    @Test func bothInputsAreMixedOnTheTranscriptTimelineAndPausesAreLeftOut() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = AudioArchive(rootDirectoryURL: root)
        let id = UUID()
        let recorder = try SessionAudioRecorder(meetingID: id, archive: archive) { Issue.record($0) }
        let clock = RecordingClock()
        let call = await AudioChannel(kind: .call, meter: LevelAccumulator())
        let mic = await AudioChannel(kind: .microphone, meter: LevelAccumulator())
        let callSink = call.sink(for: LiveTranscriber(), clock: clock, recorder: recorder)
        let micSink = mic.sink(for: LiveTranscriber(), clock: clock, recorder: recorder)

        // Call audio from 0 to 1 s. The mic opens late and speaks from 2 to 3 s.
        clock.open(at: 100)
        callSink(CapturedAudio(buffer: try buffer(seconds: 1, level: 0.5), level: 1, hostTime: 100))
        micSink(CapturedAudio(buffer: try buffer(seconds: 1, level: 0.5), level: 1, hostTime: 102))
        // A 50 s pause, then the call from 4 to 5 s on the recording's clock.
        clock.pause()
        clock.open(at: 153)
        callSink(CapturedAudio(buffer: try buffer(seconds: 1, level: 0.5), level: 1, hostTime: 154))
        await recorder.close()

        #expect(archive.unfinishedMeetingIDs == [id] && archive.savedMeetingIDs.isEmpty)
        #expect(try archive.finish(id))
        #expect(archive.unfinishedMeetingIDs.isEmpty && archive.savedMeetingIDs == [id])

        let audio = try samples(of: archive.url(for: id))
        #expect(abs(Double(audio.count) / 16_000 - 5) < 0.15)
        for speech in [(0.1, 0.9), (2.1, 2.9), (4.1, 4.9)] { #expect(loudness(audio, speech.0, speech.1) > 0.2) }
        for silence in [(1.1, 1.9), (3.1, 3.9)] { #expect(loudness(audio, silence.0, silence.1) < 0.02) }

        let mode = try FileManager.default.attributesOfItem(atPath: archive.directory.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test func aRecordingWithoutAudioLeavesNothingBehind() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = AudioArchive(rootDirectoryURL: root)
        let id = UUID()
        let recorder = try SessionAudioRecorder(meetingID: id, archive: archive) { Issue.record($0) }
        await recorder.close()
        #expect(try !archive.finish(id))
        #expect(archive.savedMeetingIDs.isEmpty)

        let failedStart = try SessionAudioRecorder(meetingID: id, archive: archive) { Issue.record($0) }
        failedStart.append(try buffer(seconds: 0.2, level: 0.5), channel: .call)
        await failedStart.discard()
        #expect(try FileManager.default.contentsOfDirectory(atPath: archive.directory.path).isEmpty)
    }

    @MainActor @Test func savingIsOffByDefaultAndRemembered() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = temporaryFolder()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let first = MeetingController(store: MeetingStore(directoryURL: root), preferences: defaults)
        #expect(!first.savesAudio)
        #expect(!FileManager.default.fileExists(atPath: first.audioArchive.directory.path))
        first.savesAudio = true
        #expect(MeetingController(store: MeetingStore(directoryURL: root), preferences: defaults).savesAudio)
    }

    @MainActor @Test func interruptedAudioIsFinishedAtLaunchThenReplaysAndFollowsDeleteAndUndo() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(directoryURL: root)
        let speaker = SpeakerProfile(label: "Ana", colorHex: "#FF5500")
        let lines = [0.0, 1.0, 2.0].map { TranscriptSegment(speakerId: speaker.id, text: "Line at \($0).", startTime: $0, endTime: $0 + 0.9) }
        let meeting = MeetingRecord(title: "Kept", endedAt: Date(), durationSeconds: 3, speakers: [speaker], segments: lines)
        store.save(meeting)
        store.flushNow()
        let archive = AudioArchive(rootDirectoryURL: root)
        // The app was killed while recording: only uncompressed audio exists.
        let recorder = try SessionAudioRecorder(meetingID: meeting.id, archive: archive) { Issue.record($0) }
        recorder.append(try buffer(seconds: 3, level: 0.001), channel: .call)
        await recorder.close()

        let controller = MeetingController(store: store)
        controller.useOnDeviceSummaryModel = false
        try await waitUntil { controller.savedAudioIDs == [meeting.id] }
        #expect(archive.unfinishedMeetingIDs.isEmpty)

        #expect(controller.seekReplay(meeting.id, to: 1.0))
        #expect(!controller.replay.isPlaying && controller.replay.cursor.segmentID == lines[1].id)
        #expect(controller.noteTime(for: meeting.id) == 1.0)
        controller.replay.skip(by: -15)
        #expect(controller.replay.position == 0)
        controller.phase = .starting
        #expect(!controller.canReplay(meeting.id))
        controller.phase = .idle

        let removed = controller.deleteMeetings(ids: [meeting.id])
        #expect(controller.savedAudioIDs.isEmpty && controller.replay.meetingID == nil && archive.savedMeetingIDs.isEmpty)
        controller.restoreMeetings(removed, selecting: meeting.id)
        #expect(controller.savedAudioIDs == [meeting.id] && archive.savedMeetingIDs == [meeting.id])
        store.flushNow()
    }

    @MainActor @Test func cursorFindsTheLineBeingPlayed() {
        let ids = [UUID(), UUID(), UUID()]
        let lines = zip([1.0, 4.0, 9.0], ids).map { (start: $0, id: $1) }
        #expect(ReplayPlayer.line(at: 0.5, in: lines) == nil)
        #expect(ReplayPlayer.line(at: 1.0, in: lines) == ids[0])
        #expect(ReplayPlayer.line(at: 8.9, in: lines) == ids[1])
        #expect(ReplayPlayer.line(at: 500, in: lines) == ids[2])
        #expect(ReplayPlayer.line(at: 1, in: []) == nil)
    }

    /// The real recording path: the start of the demo call through the recognizer, with audio saved.
    /// Has its own switch: the model tests run at the same time and have deadlines, which one more
    /// recognition session makes them miss.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_SAVED_AUDIO"] == "1"))
    func savedDemoAudioLinesUpWithItsTranscript() async throws {
        let root = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(directoryURL: root)
        let controller = MeetingController(store: store)
        controller.savesAudio = true
        let demo = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        let seconds = 20.0
        let count = AVAudioFrameCount(demo.processingFormat.sampleRate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: demo.processingFormat, frameCapacity: count))
        try demo.read(into: buffer, frameCount: count)
        let clip = root.appendingPathComponent("clip.wav")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do { try AVAudioFile(forWriting: clip, settings: demo.fileFormat.settings).write(from: buffer) }
        controller.importAudioFile(at: clip)
        let deadline = Date().addingTimeInterval(60)
        while controller.savedAudioIDs.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        let id = try #require(controller.savedAudioIDs.first)
        let audio = try samples(of: controller.audioArchive.url(for: id))
        #expect(abs(Double(audio.count) / 16_000 - seconds) < 0.2)
        let meeting = try #require(controller.meetings.first)
        #expect(meeting.segments.count >= 2)
        for line in meeting.segments where line.duration > 1 {
            #expect(loudness(audio, line.startTime + 0.2, line.endTime - 0.2) > 0.005)
        }
        store.flushNow()
    }
}
