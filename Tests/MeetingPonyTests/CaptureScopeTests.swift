import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

struct CaptureScopeTests {
    private static let modelsEnabled = ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"

    @Test func appChoiceIsItsBundleNotItsProcessOrAudioState() {
        let idle = AudioCaptureSource.app(bundleID: "com.example.call", name: "Example Call", subtitle: "Running — tap ready")
        let inCall = AudioCaptureSource.app(bundleID: "com.example.call", name: "Example Call", subtitle: "Active audio session")
        #expect(idle == inCall && idle.id == "app-com.example.call")
        #expect(idle != .allSystemAudio && !idle.isAllSystemAudio)
        let zoom = AudioCaptureSource.app(bundleID: ZoomAudioActivity.client, name: ZoomAudioActivity.client, subtitle: "")
        #expect(zoom.name == "Zoom" && zoom.isKnownConferencingApp)

        let restored = AudioCaptureSource.saved(id: idle.id, name: "Example Call")
        #expect(restored == idle && restored?.isRunning == false)
        #expect(restored?.bundleIdentifier == "com.example.call" && restored?.name == "Example Call")
        #expect(AudioCaptureSource.saved(id: "system-all", name: nil) == .allSystemAudio)
        #expect(AudioCaptureSource.saved(id: "mic-room", name: nil) == .microphoneOnly)
        #expect(AudioCaptureSource.saved(id: "app-", name: nil) == nil)
        #expect(AudioCaptureSource.saved(id: "unknown", name: nil) == nil)
    }

    private final class RecordingTap: SystemAudioTapping {
        var started: [AudioCaptureSource] = []
        func start(source: AudioCaptureSource, onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
            started.append(source)
        }
        func stop() {}
    }

    @MainActor
    @Test(.enabled(if: modelsEnabled))
    func refreshNeverWidensAChoiceAndChoicesSurviveARestart() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        var running = true
        var subtitle = "Running — tap ready"
        let discover: () -> [AudioCaptureSource] = {
            var sources: [AudioCaptureSource] = [.allSystemAudio, .microphoneOnly]
            if running { sources.append(.app(bundleID: "com.example.call", name: "Example Call", subtitle: subtitle)) }
            return sources
        }
        let store = MeetingStore(directoryURL: directory)
        let controller = MeetingController(store: store, zoomDefaults: defaults, systemTap: RecordingTap(),
                                           zoomChanges: { AsyncStream { $0.finish() } }, sourceDiscovery: discover)
        #expect(controller.selectedSource == .allSystemAudio && controller.captureMicrophone)
        let app = try #require(controller.availableSources.first { $0.bundleIdentifier == "com.example.call" })
        controller.selectedSource = app
        controller.captureMicrophone = false
        #expect(controller.captureScopeDescription == "Example Call")

        subtitle = "Active audio session"  // the app joined a call
        controller.refreshSources()
        #expect(controller.selectedSource == app && controller.selectedSource.isRunning)
        running = false  // the app quit
        controller.refreshSources()
        #expect(controller.selectedSource == app && !controller.selectedSource.isRunning)
        #expect(controller.availableSources.contains(app))

        let reopened = MeetingController(store: store, zoomDefaults: defaults, systemTap: RecordingTap(),
                                         zoomChanges: { AsyncStream { $0.finish() } }, sourceDiscovery: discover)
        #expect(reopened.selectedSource == app && !reopened.captureMicrophone)
        reopened.captureMicrophone = true
        #expect(reopened.captureScopeDescription == "Example Call + My Mic")
    }

    @MainActor
    @Test(.enabled(if: modelsEnabled))
    func cancellingWhileStartingOpensNoInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)
        let tap = RecordingTap()
        let controller = MeetingController(store: store, systemTap: tap, zoomChanges: { AsyncStream { $0.finish() } },
                                           sourceDiscovery: { [.allSystemAudio, .microphoneOnly] })
        controller.captureMicrophone = false
        controller.startLiveConferenceCall()
        #expect(controller.phase == .starting && controller.canCancelStart)
        controller.cancelStart()
        let deadline = Date().addingTimeInterval(20)
        while controller.phase != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.phase == .idle && tap.started.isEmpty)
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
        let controller = MeetingController(store: store, systemTap: RecordingTap(),
                                           zoomChanges: { AsyncStream { $0.finish() } },
                                           sourceDiscovery: { [.allSystemAudio, .microphoneOnly] })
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
}
