import AVFoundation
import CoreAudio
import Foundation
import Testing
@testable import MeetingPony

struct CaptureScopeTests {
    private static let modelsEnabled = ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"

    private final class RecordingTap: SystemAudioTapping, MicrophoneCapturing {
        var granted = true
        var starts = 0
        func requestPermission() async -> Bool { granted }
        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
            starts += 1
        }
        func stop() {}
    }

    @MainActor
    @Test(.enabled(if: modelsEnabled))
    func deniedMicrophoneNeverOpensTheSystemTap() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let tap = RecordingTap(), mic = RecordingTap()
        mic.granted = false
        let controller = MeetingController(store: store, systemTap: tap, microphone: mic)
        controller.startLiveConferenceCall()
        let deadline = Date().addingTimeInterval(5)
        while controller.phase != .idle && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(controller.phase == .idle && tap.starts == 0 && mic.starts == 0)
        #expect(controller.errorBanner?.contains("Microphone") == true)
        #expect(controller.activeMeetingID == nil && controller.meetings.isEmpty)
    }

    @MainActor
    @Test(.enabled(if: modelsEnabled))
    func cancellingWhileStartingOpensNoInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let tap = RecordingTap()
        let controller = MeetingController(store: store, systemTap: tap, microphone: RecordingTap())
        controller.startLiveConferenceCall()
        #expect(controller.phase == .starting && controller.canCancelStart)
        controller.cancelStart()
        let deadline = Date().addingTimeInterval(20)
        while controller.phase != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.phase == .idle && tap.starts == 0)
        #expect(controller.meetings.isEmpty && controller.errorBanner == nil)
        store.flushNow()
        #expect(store.loadAll().isEmpty)
    }

    @MainActor
    @Test(.enabled(if: modelsEnabled))
    func failedDeleteKeepsTheMeetingAndSaysSo() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = MeetingStore(directoryURL: directory)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let controller = MeetingController(store: store, systemTap: RecordingTap(), microphone: RecordingTap())
        let meeting = MeetingRecord(title: "Board call")
        controller.meetings = [meeting]
        store.save(meeting)
        store.flushNow()

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        #expect(controller.deleteMeeting(id: meeting.id) == nil)
        #expect(controller.meetings.map(\.id) == [meeting.id])
        #expect(controller.errorBanner?.contains("Couldn’t delete “Board call”") == true)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(controller.deleteMeeting(id: meeting.id)?.id == meeting.id)
        #expect(controller.meetings.isEmpty && store.loadAll().isEmpty)
    }

    @Test func aggregateIncludesOnlyTheTapAndNoHeadsetInputs() throws {
        let configuration = CoreAudioProcessTap.aggregateDescription(tapUID: "test-tap")
        #expect(configuration[kAudioAggregateDeviceSubDeviceListKey as String] == nil)
        #expect(configuration[kAudioAggregateDeviceMainSubDeviceKey as String] == nil)
        let taps = try #require(configuration[kAudioAggregateDeviceTapListKey as String] as? [[String: Any]])
        #expect(taps.count == 1)
        #expect(taps.first?[kAudioSubTapUIDKey as String] as? String == "test-tap")
    }

    /// An aggregate that waits for the first tapped audio makes Core Audio hold up the tapped
    /// apps' own device starts, so a call app couldn't open its microphone to join.
    @Test func aggregateStartsWithoutWaitingForTappedAudio() {
        let configuration = CoreAudioProcessTap.aggregateDescription(tapUID: "test-tap")
        let autoStart = configuration[kAudioAggregateDeviceTapAutoStartKey as String] as? Bool
        #expect(autoStart != true)
    }

    @MainActor @Test func micActivityCannotHideMissingRemoteAudio() async throws {
        let meters = LiveMeters()
        meters.start(wallClock: false)
        defer { meters.stop() }
        meters.micAccumulator.push(0.8)
        meters.elapsedSeconds = 14
        #expect(!meters.waitingForRemoteAudio)
        meters.elapsedSeconds = 15
        try await Task.sleep(for: .milliseconds(120))
        #expect(meters.waitingForRemoteAudio)
        meters.remoteAccumulator.push(0.2)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!meters.waitingForRemoteAudio)
        meters.stop()
        meters.resume()
        #expect(!meters.waitingForRemoteAudio)
        meters.elapsedSeconds = 30
        #expect(meters.waitingForRemoteAudio)
    }

    @MainActor @Test func captureModePersistsAndIgnoresLegacyPreference() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: "captureMicrophone")
        let first = MeetingController(store: MeetingStore(directoryURL: directory), preferences: defaults,
                                      systemTap: RecordingTap(), microphone: RecordingTap())
        #expect(first.captureMode == .systemAndMic)
        #expect(first.captureScopeDescription == "All System Audio + My Mic")

        first.captureMode = .systemOnly
        #expect(first.captureScopeDescription == "System Audio Only")
        let second = MeetingController(store: MeetingStore(directoryURL: directory), preferences: defaults,
                                       systemTap: RecordingTap(), microphone: RecordingTap())
        #expect(second.captureMode == .systemOnly)

        second.captureMode = .micOnly
        let third = MeetingController(store: MeetingStore(directoryURL: directory), preferences: defaults,
                                      systemTap: RecordingTap(), microphone: RecordingTap())
        #expect(third.captureMode == .micOnly)
        #expect(third.captureScopeDescription == "Microphone Only")
    }

    @MainActor
    @Test(.enabled(if: modelsEnabled))
    func singleSourceModesOnlyOpenTheirSelectedInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)

        // System Audio Only must work even when microphone permission is denied, and never touch the mic.
        let sysTap = RecordingTap(), deniedMic = RecordingTap()
        deniedMic.granted = false
        let sysController = MeetingController(store: store, systemTap: sysTap, microphone: deniedMic)
        sysController.captureMode = .systemOnly
        sysController.startLiveConferenceCall()
        var deadline = Date().addingTimeInterval(25)
        while !sysController.phase.isRecording && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(sysController.phase == .recording(.liveCall))
        #expect(sysController.isRemoteTapActive && !sysController.isMicCaptureActive)
        #expect(sysTap.starts == 1 && deniedMic.starts == 0)
        #expect(sysController.selectedMeeting?.sourceName == "System Audio Only")
        sysController.pauseRecording()
        sysController.resumeRecording()
        deadline = Date().addingTimeInterval(5)
        while sysController.phase.isPaused && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(sysController.phase == .recording(.liveCall) && sysTap.starts == 2 && deniedMic.starts == 0)
        sysController.stopRecording()
        deadline = Date().addingTimeInterval(25)
        while sysController.phase != .idle && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(sysController.phase == .idle && sysController.errorBanner == nil)

        // Microphone Only must never open the system audio tap.
        let unusedTap = RecordingTap(), mic = RecordingTap()
        let micController = MeetingController(store: store, systemTap: unusedTap, microphone: mic)
        micController.captureMode = .micOnly
        micController.startLiveConferenceCall()
        deadline = Date().addingTimeInterval(25)
        while !micController.phase.isRecording && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(micController.phase == .recording(.liveCall))
        #expect(!micController.isRemoteTapActive && micController.isMicCaptureActive)
        #expect(unusedTap.starts == 0 && mic.starts == 1)
        #expect(micController.selectedMeeting?.sourceName == "Microphone Only")
        micController.pauseRecording()
        micController.resumeRecording()
        deadline = Date().addingTimeInterval(5)
        while micController.phase.isPaused && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(micController.phase == .recording(.liveCall) && unusedTap.starts == 0 && mic.starts == 2)
        micController.stopRecording()
        deadline = Date().addingTimeInterval(25)
        while micController.phase != .idle && Date() < deadline { try await Task.sleep(for: .milliseconds(25)) }
        #expect(micController.phase == .idle && micController.errorBanner == nil)
    }
}
