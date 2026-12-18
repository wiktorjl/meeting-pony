import AVFoundation
import AppKit
import Foundation
import SwiftUI

struct MeetingPonyApp: App {
    @StateObject private var controller = MeetingController(zoomDefaults: .standard)
    @AppStorage("hardwareFinish") private var hardwareFinishRaw = HardwareFinish.system.rawValue
    @Environment(\.openWindow) private var openWindow

    private var hardwareFinish: HardwareFinish {
        HardwareFinish(rawValue: hardwareFinishRaw) ?? .system
    }

    var body: some Scene {
        WindowGroup("Meeting Pony", id: "main") {
            MainWindowView(controller: controller)
                .preferredColorScheme(hardwareFinish.preferredColorScheme)
                .tint(AppTheme.signalOrange)
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    if CommandLine.arguments.contains("--auto-demo") {
                        controller.playDemoAudioOutLoud = false
                        controller.demoSpeed = Double(Diagnostics.environment("MEETINGPONY_DEMO_SPEED") ?? "") ?? 2.0
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            controller.startLiveDemoCall()
                        }
                        if Diagnostics.environment("MEETINGPONY_HIDE") == "1" {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NSApp.hide(nil) }
                        }
                    }
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                if controller.phase.canStop {
                    Button(controller.phase.isPaused ? "Resume Recording" : "Pause Recording") {
                        controller.togglePause()
                    }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    Button("Stop Recording") { controller.stopRecording() }
                        .keyboardShortcut("r", modifiers: .command)
                } else if controller.canCancelStart {
                    Button("Cancel Recording") { controller.cancelStart() }
                        .keyboardShortcut("r", modifiers: .command)
                } else {
                    Button("Start Recording (\(controller.captureScopeDescription))") { controller.startLiveConferenceCall() }
                        .keyboardShortcut("r", modifiers: .command)
                        .disabled(controller.phase.isBusy)
                }
                Divider()
                Button("Transcribe Audio File…") { controller.importAudioFile() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(controller.phase.isBusy)
                Button("Run Demo Call") { controller.startLiveDemoCall() }
                    .disabled(controller.phase.isBusy)
                Divider()
                ZoomRecordingControls(controller: controller)
            }
            CommandGroup(after: .toolbar) {
                Divider()
                Menu("Hardware Finish") {
                    Picker("Hardware Finish", selection: $hardwareFinishRaw) {
                        ForEach(HardwareFinish.allCases) { finish in
                            Text(finish.label).tag(finish.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                }
                Button("Cycle Hardware Finish") {
                    hardwareFinishRaw = hardwareFinish.next.rawValue
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra {
            if controller.phase.canStop {
                Button(controller.phase.isPaused ? "Resume Recording" : "Pause Recording") {
                    controller.togglePause()
                }
                Button("Stop Recording") { controller.stopRecording() }
            } else if controller.canCancelStart {
                Button("Cancel Recording") { controller.cancelStart() }
            } else {
                Button("Start Recording (\(controller.captureScopeDescription))") {
                    NSApp.activate(ignoringOtherApps: true)
                    controller.startLiveConferenceCall()
                }
                .disabled(controller.phase.isBusy)
            }
            Divider()
            ZoomRecordingControls(controller: controller)
            Divider()
            Button("Show Meeting Pony") {
                NSApp.activate(ignoringOtherApps: true)
                if let win = NSApp.windows.first(where: { $0.canBecomeMain }) {
                    win.makeKeyAndOrderFront(nil)
                } else {
                    openWindow(id: "main")
                }
            }
            Button("Quit Meeting Pony") { NSApp.terminate(nil) }
        } label: {
            MenuBarStatusLabel(meters: controller.meters, phase: controller.phase)
        }
    }
}

private struct MenuBarStatusLabel: View {
    @ObservedObject var meters: LiveMeters
    let phase: RecordingPhase

    var body: some View {
        if phase.isRecording {
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                Text(formatClock(meters.elapsedSeconds))
                    .monospacedDigit()
            }
        } else if phase.isPaused {
            HStack(spacing: 4) {
                Image(systemName: "pause.circle.fill")
                Text(formatClock(meters.elapsedSeconds))
                    .monospacedDigit()
            }
        } else {
            Image(systemName: "waveform")
        }
    }

    private func formatClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Headless End-to-End Pipeline Verification CLI

enum PipelineVerifier {
    static func runAndExit() -> Never {
        let sem = DispatchSemaphore(value: 0)
        var exitCode: Int32 = 0

        Task {
            do {
                guard let demoURL = AudioFileStreamer.bundledDemoCallURL() else {
                    fputs("ERROR: demo_call.wav not found in bundle.\n", stderr)
                    exitCode = 1
                    sem.signal()
                    return
                }

                print("=== Meeting Pony End-to-End Pipeline Verification ===")
                print("Audio file: \(demoURL.path)")

                let diarizer = VoiceDiarizer()
                _ = await NeuralSpeakerEmbedder.shared.waitUntilReady(timeout: 300)
                _ = await SpeakerActivityModelStore.shared.waitUntilReady(timeout: 300)
                diarizer.reset()
                let transcriber = LiveTranscriber()
                let summarizer = MeetingSummarizer()

                var meeting = MeetingRecord(
                    title: "Pipeline Verification Call",
                    sourceName: "demo_call.wav (3 Speakers)"
                )

                let lock = NSLock()
                var volatileCount = 0

                try await transcriber.start(
                    onEvent: { event in
                        lock.lock()
                        defer { lock.unlock() }
                        if event.isFinal {
                            for piece in diarizer.assignSpeakers(for: event) {
                                let sp = piece.speaker
                                if let sIdx = meeting.speakers.firstIndex(where: { $0.id == sp.id }) {
                                    meeting.speakers[sIdx] = sp
                                } else {
                                    meeting.speakers.append(sp)
                                }
                                if var last = meeting.segments.last, last.speakerId == sp.id {
                                    last.text += " " + piece.text
                                    last.endTime = max(last.endTime, piece.endTime)
                                    meeting.segments[meeting.segments.count - 1] = last
                                } else {
                                    meeting.segments.append(
                                        TranscriptSegment(
                                            speakerId: sp.id,
                                            text: piece.text,
                                            startTime: piece.startTime,
                                            endTime: piece.endTime,
                                            source: .liveDemo,
                                            confidence: event.confidence
                                        )
                                    )
                                }
                                meeting.durationSeconds = max(meeting.durationSeconds, piece.endTime)
                            }
                        } else {
                            volatileCount += 1
                        }
                    },
                    onError: { err in
                        fputs("Transcription error: \(err)\n", stderr)
                    }
                )

                // Stream demo_call.wav through the exact same AudioFileStreamer (fast mode)
                let streamDone = DispatchSemaphore(value: 0)
                let streamer = AudioFileStreamer()
                try streamer.start(
                    fileURL: demoURL,
                    playAudioOutLoud: false,
                    speedMultiplier: 0,
                    onAudio: { audio in
                        diarizer.appendAudio(audio.buffer)
                        transcriber.appendBuffer(audio.buffer)
                    },
                    onProgress: { _, _ in },
                    onFinished: {
                        streamDone.signal()
                    }
                )

                streamDone.wait()
                diarizer.finishInput()
                await transcriber.stopAndFinalize()

                print("\n--- Live Events ---")
                print("Volatile live updates emitted: \(volatileCount)")
                print("Finalized transcript turns:    \(meeting.segments.count)")
                print("Distinct speakers recognized:  \(meeting.speakers.count)")
                for sp in meeting.speakers {
                    print("  • \(sp.label): \(sp.segmentCount) turns, \(String(format: "%.1fs", sp.totalSpeakingSeconds))")
                }

                print("\n--- Transcript ---")
                print(meeting.formattedTranscriptText())

                print("\n--- Summarizing (\(SummaryTemplate.default.name)) ---")
                var summaryText = ""
                if let reason = MeetingSummarizer.unavailableReason {
                    print("Skipped: \(reason)")
                } else {
                    summaryText = try await summarizer.summarize(
                        meeting: meeting,
                        systemPrompt: SummaryTemplate.default.systemPrompt,
                        onPartial: { _ in }
                    )
                    print(summaryText)
                }

                // Sanity assertions
                if meeting.segments.count < 3 {
                    fputs("FAIL: Expected at least 3 finalized transcript turns.\n", stderr)
                    exitCode = 2
                } else if meeting.speakers.count < 2 {
                    fputs("FAIL: Expected at least 2 distinct speakers recognized.\n", stderr)
                    exitCode = 3
                } else if MeetingSummarizer.unavailableReason == nil && summaryText.isEmpty {
                    fputs("FAIL: Expected a non-empty summary.\n", stderr)
                    exitCode = 4
                } else {
                    print("\nPASS: End-to-end transcription, speaker recognition, and summarization verified!")
                }
            } catch {
                fputs("FAIL: \(error)\n", stderr)
                exitCode = 1
            }
            sem.signal()
        }

        sem.wait()
        exit(exitCode)
    }
}

// Entry point. The diagnostic modes are only in development builds (see Diagnostics).
if Diagnostics.isEnabled, let i = CommandLine.arguments.firstIndex(of: "--embed-matrix") {
    // Pairwise neural speaker-embedding cosine similarity between 16 kHz mono WAV files (diagnostic)
    let files = Array(CommandLine.arguments[(i + 1)...])
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        _ = await NeuralSpeakerEmbedder.shared.waitUntilReady(timeout: 300)
        var embs: [[Float]] = []
        for f in files {
            let file = try! AVAudioFile(forReading: URL(fileURLWithPath: f))
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try! file.read(into: buf)
            let audio = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
            embs.append(NeuralSpeakerEmbedder.shared.embed(VoiceDiarizer.voicedAudio(audio)) ?? [])
        }
        let names = files.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        print("".padding(toLength: 12, withPad: " ", startingAt: 0) + names.map { $0.padding(toLength: 10, withPad: " ", startingAt: 0) }.joined())
        for (a, ea) in embs.enumerated() {
            var row = names[a].padding(toLength: 12, withPad: " ", startingAt: 0)
            for eb in embs {
                let d = zip(ea, eb).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                row += String(format: "%-10.2f", d)
            }
            print(row)
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
} else if Diagnostics.isEnabled, let i = CommandLine.arguments.firstIndex(of: "--diarize-eval"), CommandLine.arguments.count > i + 2 {
    DiarizationEval.runAndExit(path: CommandLine.arguments[i + 1], engine: CommandLine.arguments[i + 2])
} else if Diagnostics.isEnabled, let i = CommandLine.arguments.firstIndex(of: "--latency-probe"), CommandLine.arguments.count > i + 1 {
    let mode = CommandLine.arguments.count > i + 2 ? CommandLine.arguments[i + 2] : "app"
    LatencyProbe.runAndExit(path: CommandLine.arguments[i + 1], mode: mode)
} else if Diagnostics.isEnabled, CommandLine.arguments.contains("--verify-pipeline") {
    PipelineVerifier.runAndExit()
} else {
    MeetingPonyApp.main()
}
