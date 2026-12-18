import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

struct RecordingControlTests {
    @Test func zoomRequiresCallAudioAndDebouncesDeviceChanges() {
        var detector = ZoomCallDetector()
        var notification = ZoomAudioActivity()
        notification.observe(bundleID: "us.zoom.xos", input: false, output: true)
        notification.observe(bundleID: "com.other.app", input: true, output: true)
        #expect(detector.update(notification, at: 0) == nil)
        #expect(detector.update(notification, at: 5) == nil)

        var call = notification
        call.observe(bundleID: "us.zoom.xos", input: true, output: false)
        #expect(detector.update(call, at: 6) == nil)
        #expect(detector.update(.init(), at: 6.5) == nil)
        #expect(detector.update(call, at: 7) == nil)
        #expect(detector.update(call, at: 8) == .began)
        // Muting, switching devices and continuing after a manual Stop cannot retrigger.
        #expect(detector.update(notification, at: 12) == nil)
        #expect(detector.update(notification, at: 25) == nil)
        #expect(detector.update(.init(), at: 26) == nil)
        #expect(detector.update(call, at: 28) == nil)
        #expect(detector.update(call, at: 30) == nil)
        #expect(detector.update(.init(), at: 31) == nil)
        #expect(detector.update(.init(), at: 35) == .ended)
        #expect(detector.update(.init(), at: 37) == nil)

        var muted = ZoomAudioActivity()
        muted.observe(bundleID: "us.zoom.ZoomMeeting", input: false, output: true)
        #expect(detector.update(muted, at: 41) == nil)
        #expect(detector.update(muted, at: 42) == .began)
    }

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
    private final class TestTap: SystemAudioTapping {
        var source: AudioCaptureSource?
        var input: (@Sendable (CapturedAudio) -> Void)?
        var failStart = false

        func start(source: AudioCaptureSource, onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
            if failStart { throw CoreAudioTapError.failedToStartDevice(-1) }
            self.source = source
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
    func zoomOptInPauseResumeAndCallEnd() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = MeetingStore(directoryURL: directory)
        let tap = TestTap()
        let (changes, events) = AsyncStream<ZoomCallDetector.Change>.makeStream()
        let controller = MeetingController(store: store, zoomDefaults: defaults, systemTap: tap, zoomChanges: { changes })
        #expect(!controller.autoRecordZoom)
        #expect(!controller.includeMicInZoomRecordings)
        controller.includeMicInZoomRecordings = true
        #expect(defaults.bool(forKey: "includeMicInZoomRecordings"))
        controller.includeMicInZoomRecordings = false
        controller.selectedSource = .microphoneOnly
        controller.autoRecordZoom = true
        #expect(defaults.bool(forKey: "autoRecordZoom"))
        let reopened = MeetingController(store: store, zoomDefaults: defaults, systemTap: TestTap(),
                                         zoomChanges: { AsyncStream { $0.finish() } })
        #expect(reopened.autoRecordZoom && !reopened.includeMicInZoomRecordings)
        events.yield(.began)
        try await waitUntil { controller.phase.isRecording }
        let meetingID = try #require(controller.activeMeetingID)
        #expect(controller.selectedSource == .microphoneOnly)
        #expect(controller.isAutomaticZoomRecording && !controller.isMicCaptureActive)
        #expect(tap.source == .zoom)
        let audio = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        try tap.send(audio, seconds: 9)
        controller.pauseRecording()
        #expect(controller.phase.isPaused && controller.phase.canStop && controller.phase.isBusy)
        #expect(!controller.isRemoteTapActive && tap.input == nil)
        let frozen = controller.elapsedSeconds
        try await waitUntil { !controller.meetings[0].segments.isEmpty }
        let first = try #require(controller.selectedMeeting?.segments.first)
        events.yield(.began)
        try await Task.sleep(for: .milliseconds(150))
        #expect(controller.elapsedSeconds == frozen)
        #expect(controller.activeMeetingID == meetingID)
        #expect(controller.recognition.meetingID == meetingID)
        #expect(controller.meetings.count == 1)
        tap.failStart = true
        controller.resumeRecording()
        #expect(controller.phase.isPaused && controller.errorBanner != nil && tap.input == nil)
        tap.failStart = false
        controller.togglePause()
        #expect(controller.phase.isRecording && controller.isRemoteTapActive)
        #expect(controller.errorBanner == nil && tap.source == .zoom)
        try tap.send(audio, seconds: 14)
        controller.pauseRecording()
        events.yield(.ended)
        try await waitUntil { controller.phase == .idle }
        #expect(!controller.isAutomaticZoomRecording && controller.activeMeetingID == nil)
        store.flushNow()
        let saved = try #require(store.loadAll().first)
        #expect(saved.id == meetingID && saved.endedAt != nil)
        #expect(saved.segments.first?.id == first.id)
        #expect(saved.segments.contains { $0.endTime > 13 })

        events.yield(.began)
        try await waitUntil { controller.phase.isRecording }
        #expect(controller.activeMeetingID != meetingID && controller.meetings.count == 2)
        controller.autoRecordZoom = false
        try await waitUntil { controller.phase == .idle }
        #expect(!defaults.bool(forKey: "autoRecordZoom") && tap.input == nil)
        events.yield(.began)
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.phase == .idle && controller.meetings.count == 2)
        store.flushNow()
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func pausedDemoDoesNotAdvanceOrYieldToZoom() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let (changes, events) = AsyncStream<ZoomCallDetector.Change>.makeStream()
        let controller = MeetingController(store: store, systemTap: TestTap(), zoomChanges: { changes })
        controller.autoRecordZoom = true
        controller.playDemoAudioOutLoud = false
        controller.demoSpeed = 2
        controller.startLiveDemoCall()
        try await waitUntil { controller.elapsedSeconds >= 0.3 }
        let id = try #require(controller.activeMeetingID)
        controller.togglePause()
        let elapsed = controller.elapsedSeconds
        let progress = controller.meters.demoProgress
        events.yield(.began)
        events.yield(.ended)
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
