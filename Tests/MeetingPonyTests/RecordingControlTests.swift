import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

struct RecordingControlTests {
    @MainActor @Test func elapsedTimeExcludesPauses() async throws {
        let meters = LiveMeters()
        meters.start(wallClock: true)
        try await Task.sleep(for: .milliseconds(80))
        meters.stop()
        let paused = meters.elapsedSeconds
        #expect(paused > 0)
        try await Task.sleep(for: .milliseconds(180))
        #expect(meters.elapsedSeconds == paused)
        let resumedAt = ProcessInfo.processInfo.systemUptime
        meters.resume()
        try await Task.sleep(for: .milliseconds(80))
        meters.stop()
        #expect(meters.elapsedSeconds > paused)
        #expect(meters.elapsedSeconds - paused <= ProcessInfo.processInfo.systemUptime - resumedAt + 0.01)
    }

    /// Use the real speech and diarization pipeline with the demo audio in place
    /// of a hardware tap. No user call, microphone or audio permissions are needed.
    private final class TestTap: SystemAudioTapping, MicrophoneCapturing {
        func requestPermission() async -> Bool { true }
        private let lock = NSLock()
        private var handler: (@Sendable (CapturedAudio) -> Void)?
        var input: (@Sendable (CapturedAudio) -> Void)? {
            get { lock.withLock { handler } }
            set { lock.withLock { handler = newValue } }
        }
        var failStart = false

        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
            if failStart { throw CoreAudioTapError.failedToStartDevice(-1) }
            input = onAudio
        }

        func stop() { input = nil }

        func send(_ file: AVAudioFile, seconds: Int) throws {
            let input = try #require(input)
            let resampler = StreamingAudioResampler()
            let count = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
            for _ in 0..<(seconds * 10) {
                try file.read(into: buffer, frameCount: count)
                let converted = try #require(resampler.convertTo16kMono(buffer))
                input(CapturedAudio(buffer: converted.buffer, level: converted.level,
                                    hostTime: ProcessInfo.processInfo.systemUptime))
            }
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(35)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func bothInputsAreRequiredAndLegacySettingsAreIgnored() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = MeetingStore(directoryURL: directory)
        defaults.set("app-us.zoom.xos", forKey: "captureSourceID")
        defaults.set(true, forKey: "autoRecordZoom")
        defaults.set(false, forKey: "captureMicrophone")
        let tap = TestTap(), mic = TestTap()
        let controller = MeetingController(store: store, preferences: defaults, systemTap: tap, microphone: mic)
        #expect(controller.phase == .idle && tap.input == nil && mic.input == nil)
        #expect(controller.captureScopeDescription == "All System Audio + My Mic")
        mic.failStart = true
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase == .idle }
        #expect(controller.errorBanner != nil && controller.meetings.isEmpty)
        #expect(tap.input == nil && mic.input == nil)
        mic.failStart = false
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase.isRecording }
        let meetingID = try #require(controller.activeMeetingID)
        #expect(controller.selectedMeeting?.sourceName == controller.captureScopeDescription)
        if controller.parakeetInstalled { #expect(controller.transcriptionEngineLabel == "Parakeet Ultra") }
        #expect(controller.isMicCaptureActive && controller.isRemoteTapActive)
        #expect(tap.input != nil && mic.input != nil)
        let audio = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        try tap.send(audio, seconds: 9)
        controller.pauseRecording()
        #expect(controller.phase.isPaused && controller.phase.canStop && controller.phase.isBusy)
        #expect(!controller.isRemoteTapActive && !controller.isMicCaptureActive)
        let frozen = controller.elapsedSeconds
        // Device teardown and restart run asynchronously, even with a test tap.
        try await waitUntil { tap.input == nil && mic.input == nil }
        try await waitUntil { !controller.meetings[0].segments.isEmpty }
        let first = try #require(controller.selectedMeeting?.segments.first)
        try await Task.sleep(for: .milliseconds(150))
        #expect(controller.elapsedSeconds == frozen)
        #expect(controller.activeMeetingID == meetingID)
        #expect(controller.recognition.meetingID == meetingID)
        #expect(controller.meetings.count == 1)
        tap.failStart = true
        controller.resumeRecording()
        try await waitUntil { controller.errorBanner != nil }
        #expect(controller.phase.isPaused && controller.errorBanner != nil && tap.input == nil)
        tap.failStart = false
        controller.togglePause()
        try await waitUntil { controller.phase.isRecording }
        #expect(controller.phase.isRecording && controller.isRemoteTapActive)
        #expect(controller.errorBanner == nil && tap.input != nil && mic.input != nil)
        try tap.send(audio, seconds: 14)
        controller.pauseRecording()
        controller.stopRecording()
        try await waitUntil { controller.phase == .idle }
        #expect(controller.activeMeetingID == nil && tap.input == nil && mic.input == nil)
        store.flushNow()
        let saved = try #require(store.loadAll().first)
        #expect(saved.id == meetingID && saved.endedAt != nil)
        #expect(saved.segments.first?.id == first.id)
        #expect(saved.segments.contains { $0.endTime > 13 })
        #expect(saved.liveNotes?.processed == saved.segments.count)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func pausedDemoDoesNotAdvanceOrStartHardware() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let tap = TestTap(), mic = TestTap()
        let controller = MeetingController(store: store, systemTap: tap, microphone: mic)
        controller.playDemoAudioOutLoud = false
        controller.demoSpeed = 2
        controller.startLiveDemoCall()
        try await waitUntil { controller.elapsedSeconds >= 0.3 }
        let id = try #require(controller.activeMeetingID)
        controller.togglePause()
        let elapsed = controller.elapsedSeconds
        let progress = controller.meters.demoProgress
        #expect(tap.input == nil && mic.input == nil)
        try await Task.sleep(for: .milliseconds(350))
        #expect(controller.phase == .paused(.liveDemo))
        #expect(controller.elapsedSeconds == elapsed && controller.meters.demoProgress == progress)
        #expect(controller.activeMeetingID == id && controller.meetings.count == 1)
        controller.resumeRecording()
        try await waitUntil { controller.elapsedSeconds > elapsed + 0.3 }
        controller.pauseRecording()
        controller.stopRecording()
        try await waitUntil { controller.phase == .idle }
        #expect(controller.selectedMeeting?.id == id && controller.selectedMeeting?.endedAt != nil)
        store.flushNow()
    }
}
