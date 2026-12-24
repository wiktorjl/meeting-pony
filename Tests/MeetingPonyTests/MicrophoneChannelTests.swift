import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

/// The microphone and the call as separate inputs of one recording, through the controller, with
/// stand-ins for both captures. They deliver the demo call stamped with capture times, as the real
/// captures do, so no hardware or permission is needed and nothing has to play in real time.
@MainActor
struct MicrophoneChannelTests {
    private static let modelsEnabled = ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"

    final class StandInCapture: SystemAudioTapping, MicrophoneCapturing, @unchecked Sendable {
        var onAudio: (@Sendable (CapturedAudio) -> Void)?
        var onEvent: (@Sendable (CaptureEvent) -> Void)?

        func requestPermission() async -> Bool { true }
        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {
            self.onAudio = onAudio
            self.onEvent = onEvent
        }
        func stop() {
            onAudio = nil
            onEvent = nil
        }
    }

    /// The demo call's first `seconds` as 100 ms 16 kHz buffers.
    private func demo(seconds: Int) throws -> [AVAudioPCMBuffer] {
        let file = try AVAudioFile(forReading: #require(AudioFileStreamer.bundledDemoCallURL()))
        let resampler = StreamingAudioResampler()
        let count = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        return try (0..<(seconds * 10)).map { _ in
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
            try file.read(into: buffer, frameCount: count)
            return try #require(resampler.convertTo16kMono(buffer)?.buffer)
        }
    }

    private func scaled(_ buffer: AVAudioPCMBuffer, by gain: Float) -> CapturedAudio {
        let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength)!
        copy.frameLength = buffer.frameLength
        var sumSquares: Float = 0
        for i in 0..<Int(buffer.frameLength) {
            let value = buffer.floatChannelData![0][i] * gain
            copy.floatChannelData![0][i] = value
            sumSquares += value * value
        }
        let level = StreamingAudioResampler.perceptualLevel(fromRMS: sqrt(sumSquares / Float(max(1, buffer.frameLength))))
        return CapturedAudio(buffer: copy, level: level, hostTime: 0)
    }

    /// Delivers both inputs' audio for the same moments, as two live captures would.
    private func feed(call: StandInCapture, callGain: Float, mic: StandInCapture, micGain: Float, buffers: [AVAudioPCMBuffer]) throws {
        let callInput = try #require(call.onAudio)
        let micInput = try #require(mic.onAudio)
        let start = ProcessInfo.processInfo.systemUptime
        for (i, buffer) in buffers.enumerated() {
            let time = start + Double(i) * 0.1
            let callAudio = scaled(buffer, by: callGain), micAudio = scaled(buffer, by: micGain)
            callInput(CapturedAudio(buffer: callAudio.buffer, level: callAudio.level, hostTime: time))
            micInput(CapturedAudio(buffer: micAudio.buffer, level: micAudio.level, hostTime: time))
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(40)
        while !condition() && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition())
    }

    private func makeController(call: StandInCapture, mic: StandInCapture, directory: URL) -> MeetingController {
        MeetingController(store: MeetingStore(directoryURL: directory), systemTap: call, microphone: mic)
    }

    /// The microphone hears the call through the speakers. None of that becomes your lines,
    /// including the sentence Pause cuts off, which is finished after the call input has closed.
    @Test(.enabled(if: modelsEnabled))
    func microphoneEchoOfTheCallIsDropped() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let call = StandInCapture(), mic = StandInCapture()
        let controller = makeController(call: call, mic: mic, directory: directory)
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase.isRecording }
        #expect(controller.isRemoteTapActive && controller.isMicCaptureActive)

        try feed(call: call, callGain: 1, mic: mic, micGain: 0.4, buffers: demo(seconds: 12))
        controller.pauseRecording()
        // The first speaker's last sentence ends at 9.7 s; the microphone's copy is finished by then too.
        try await waitUntil {
            controller.selectedMeeting?.segments.contains { $0.source == .remoteCall && $0.text.contains("Friday") } == true
        }
        try await Task.sleep(for: .seconds(2))
        controller.stopRecording()
        try await waitUntil { controller.phase == .idle }

        let segments = try #require(controller.selectedMeeting?.segments)
        #expect(segments.contains { $0.source == .remoteCall })
        #expect(!segments.contains { $0.source == .localMicrophone },
                "echo kept: \(segments.filter { $0.source == .localMicrophone }.map(\.text))")
    }

    /// Reflections and a 55 ms delay break sample-for-sample echo matching.
    /// Feed the mic first so neither the previews nor final results can rely
    /// on the system recognizer being first.
    @Test(.enabled(if: modelsEnabled))
    func roomPlaybackDoesNotCreateASecondSpeaker() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let call = StandInCapture(), mic = StandInCapture()
        let controller = makeController(call: call, mic: mic, directory: directory)
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase.isRecording }
        let remote = try #require(call.onAudio), local = try #require(mic.onAudio)
        let buffers = try demo(seconds: 12)
        let samples = buffers.flatMap { Array(UnsafeBufferPointer(start: $0.floatChannelData![0], count: Int($0.frameLength))) }
        let start = ProcessInfo.processInfo.systemUptime
        var offset = 0
        for buffer in buffers {
            let copy = scaled(buffer, by: 0)
            for i in 0..<Int(buffer.frameLength) {
                func delayed(_ n: Int) -> Float { offset + i >= n ? samples[offset + i - n] : 0 }
                copy.buffer.floatChannelData![0][i] = 0.40 * delayed(880) + 0.29 * delayed(982) - 0.22 * delayed(1_101)
            }
            let time = start + Double(offset) / 16_000
            local(CapturedAudio(buffer: copy.buffer, level: 0.3, hostTime: time))
            remote(CapturedAudio(buffer: buffer, level: 0.8, hostTime: time))
            offset += Int(buffer.frameLength)
        }
        controller.stopRecording()
        try await waitUntil { controller.phase == .idle }
        let meeting = try #require(controller.selectedMeeting)
        let micLines = meeting.segments.filter { $0.source == .localMicrophone }
        #expect(micLines.isEmpty, "Repeated lines: \(micLines.map(\.text))")
        #expect(meeting.segments.contains { $0.text.contains("Friday") })
        #expect(meeting.speakers.count == Set(meeting.segments.map(\.speakerId)).count)
        #expect(meeting.liveNotes?.processed == meeting.segments.count)
        #expect(controller.liveCaptions.items.isEmpty)
    }

    /// With nothing on the call at the time, the same speech on the microphone is someone in the room.
    @Test(.enabled(if: modelsEnabled))
    func microphoneSpeechDuringASilentCallIsKept() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let call = StandInCapture(), mic = StandInCapture()
        let controller = makeController(call: call, mic: mic, directory: directory)
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase.isRecording }

        try feed(call: call, callGain: 0, mic: mic, micGain: 0.4, buffers: demo(seconds: 12))
        try await waitUntil { controller.selectedMeeting?.segments.contains { $0.source == .localMicrophone } == true }
        controller.stopRecording()
        try await waitUntil { controller.phase == .idle }
        let mine = try #require(controller.selectedMeeting?.segments.filter { $0.source == .localMicrophone })
        #expect(mine.map(\.text).joined(separator: " ").localizedCaseInsensitiveContains("morning"))
        #expect(!(controller.selectedMeeting?.segments.contains { $0.source == .remoteCall } ?? true))
    }

    /// Two independent speakers, simultaneous: the first and second demo turns on separate inputs.
    @Test(.enabled(if: modelsEnabled))
    func microphoneCommitmentDuringRemoteSpeechSurvives() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let call = StandInCapture(), mic = StandInCapture()
        let controller = makeController(call: call, mic: mic, directory: dir)
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase.isRecording }
        let remote = try #require(call.onAudio), local = try #require(mic.onAudio)
        let buffers = try demo(seconds: 24)
        let start = ProcessInfo.processInfo.systemUptime
        for i in 0..<130 {
            let t = start + Double(i) * 0.1
            let a = scaled(buffers[i], by: i < 101 ? 1 : 0)
            let b = scaled(buffers[i + 102], by: i < 111 ? 0.7 : 0)
            remote(CapturedAudio(buffer: a.buffer, level: a.level, hostTime: t))
            local(CapturedAudio(buffer: b.buffer, level: b.level, hostTime: t))
        }
        try await waitUntil { controller.selectedMeeting?.segments.contains { $0.source == .remoteCall } == true }
        controller.stopRecording()
        try await waitUntil { controller.phase == .idle }
        let meeting = try #require(controller.selectedMeeting)
        let turns = meeting.segments
        #expect(meeting.liveNotes?.processed == turns.count)
        #expect(meeting.liveNotes?.active(.action).contains { $0.latest.deadline?.contains("Wednesday") == true } == true)
        #expect(turns.contains { $0.source == .localMicrophone && $0.text.contains("Wednesday") })
        #expect(turns.contains { $0.source == .remoteCall && $0.text.contains("Friday") })
    }

    /// A capture that stops delivering says so in the interruption banner, and the banner goes when audio returns.
    @Test(.enabled(if: modelsEnabled))
    func interruptedInputsAreReportedAndCleared() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let call = StandInCapture(), mic = StandInCapture()
        let controller = makeController(call: call, mic: mic, directory: directory)
        controller.startLiveConferenceCall()
        try await waitUntil { controller.phase.isRecording }
        let micEvent = try #require(mic.onEvent)
        let callEvent = try #require(call.onEvent)

        // Order 1: mic drops + call drops -> mic recovers -> call warning stays visible -> call recovers -> cleared.
        micEvent(.interrupted)
        try await waitUntil { controller.interruptionBanner?.contains("microphone stopped") == true }
        #expect(controller.errorBanner == nil)
        callEvent(.interrupted)
        try await waitUntil {
            controller.interruptionBanner?.contains("System audio and your microphone stopped") == true
        }
        // The microphone recovering doesn't hide the call's problem.
        micEvent(.resumed)
        try await waitUntil { controller.interruptionBanner?.contains("System audio stopped") == true }
        callEvent(.resumed)
        try await waitUntil { controller.interruptionBanner == nil }

        // Order 2: mic drops + call drops -> call recovers -> mic warning STILL stays visible -> mic recovers -> cleared.
        micEvent(.interrupted)
        try await waitUntil { controller.interruptionBanner?.contains("microphone stopped") == true }
        callEvent(.interrupted)
        try await waitUntil {
            controller.interruptionBanner?.contains("System audio and your microphone stopped") == true
        }
        callEvent(.resumed)
        try await waitUntil { controller.interruptionBanner?.contains("microphone stopped") == true }
        micEvent(.resumed)
        try await waitUntil { controller.interruptionBanner == nil }

        // Events from an input that has been closed are ignored.
        controller.pauseRecording()
        callEvent(.interrupted)
        try await Task.sleep(for: .milliseconds(200))
        #expect(controller.interruptionBanner == nil)
        controller.resumeRecording()
        try await waitUntil { controller.phase.isRecording }
        callEvent(.interrupted) // Late notice from the input closed by Pause.
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.phase.isRecording && controller.interruptionBanner == nil)

        // Stopping during an active interruption clears the interruption banner immediately.
        let resumedMicEvent = try #require(mic.onEvent)
        resumedMicEvent(.interrupted)
        try await waitUntil { controller.interruptionBanner?.contains("microphone stopped") == true }
        controller.stopRecording()
        #expect(controller.interruptionBanner == nil)
        try await waitUntil { controller.phase == .idle }
        #expect(controller.interruptionBanner == nil)
    }
}
