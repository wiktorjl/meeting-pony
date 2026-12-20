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
}
