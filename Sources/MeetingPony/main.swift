import AVFoundation
import AppKit
import Foundation
import SwiftUI

private enum AppLifecycle {
    static var instanceLock: InstanceLock?
}

@MainActor
final class MeetingPonyAppDelegate: NSObject, NSApplicationDelegate {
    weak var controller: MeetingController?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }

        if controller.phase != .idle {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Stop recording and quit?"
            alert.informativeText = "A recording or import is in progress. Meeting Pony will finish saving the last words before quitting."
            alert.addButton(withTitle: "Finish & Quit")
            alert.addButton(withTitle: "Cancel")

            guard alert.runModal() == .alertFirstButtonReturn else {
                return .terminateCancel
            }

            Task { @MainActor in
                let saveErrors = await controller.finishAndFlushForQuit(timeout: .seconds(8))
                if !saveErrors.isEmpty || controller.hasPendingFailedSaves {
                    let quitAnyway = Self.confirmQuitDespiteSaveErrors(controller.saveErrorBanner)
                    sender.reply(toApplicationShouldTerminate: quitAnyway)
                } else {
                    sender.reply(toApplicationShouldTerminate: true)
                }
            }
            return .terminateLater
        }

        let errors = controller.flushPendingSavesForQuit()
        if !errors.isEmpty || controller.hasPendingFailedSaves {
            return Self.confirmQuitDespiteSaveErrors(controller.saveErrorBanner) ? .terminateNow : .terminateCancel
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = controller?.flushPendingSavesForQuit()
        AppLifecycle.instanceLock?.release()
        AppLifecycle.instanceLock = nil
    }

    private static func confirmQuitDespiteSaveErrors(_ detail: String?) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Some changes couldn’t be saved"
        alert.informativeText = detail ?? "Meeting Pony couldn’t save all pending changes to disk. Quitting now may lose unsaved changes."
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

struct MeetingPonyApp: App {
    @NSApplicationDelegateAdaptor(MeetingPonyAppDelegate.self) private var appDelegate
    @StateObject private var controller = MeetingController(preferences: .standard, loadAsync: true)
    @AppStorage("deckCompactMode") private var isCompactMode = false
    @AppStorage("deckFloatOnTop") private var floatOnTop = false
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("Meeting Pony", id: "main") {
            MainWindowView(controller: boundController)
                .preferredColorScheme(.dark)
                .tint(AppTheme.signalOrange)
                .onAppear {
                    appDelegate.controller = controller
                    controller.prepareTranscriptionModel()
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
                    } else {
                        controller.startCallDetection()
                    }
                }
        }
        .defaultSize(width: 960, height: 640)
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
                    Menu("Audio Source") {
                        Picker("Audio Source", selection: $controller.captureMode) {
                            ForEach(AudioCaptureMode.allCases) { mode in
                                Label(mode.menuTitle, systemImage: mode.icon).tag(mode)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                    .disabled(controller.phase.isBusy)
                }
                Toggle("Save Audio for Replay", isOn: $controller.savesAudio)
                    .disabled(controller.phase.isBusy)
                CallPromptMenuItems(controller: controller)
                AutomaticExportMenu(export: controller.automaticExport)
                Divider()
                Button("Transcribe Audio File…") { controller.importAudioFile() }
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(controller.phase.isBusy)
                Button("Run Demo Call") { controller.startLiveDemoCall() }
                    .disabled(controller.phase.isBusy)
            }
            MeetingCommands(controller: controller)
            CommandGroup(after: .toolbar) {
                Divider()
                Button("Transcript") { controller.deckCommands.send(.show(.transcript)) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Summary") { controller.deckCommands.send(.show(.summary)) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Ask") { controller.deckCommands.send(.show(.ask)) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("Notes") { controller.deckCommands.send(.show(.notes)) }
                    .keyboardShortcut("4", modifiers: .command)
                Divider()
                Toggle("Compact Call Deck", isOn: $isCompactMode)
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Toggle("Float Window on Top", isOn: $floatOnTop)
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
                Menu("Audio Source: \(controller.captureMode.shortLabel)") {
                    Picker("Audio Source", selection: $controller.captureMode) {
                        ForEach(AudioCaptureMode.allCases) { mode in
                            Label(mode.menuTitle, systemImage: mode.icon).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)
                }
                .disabled(controller.phase.isBusy)
            }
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
            MenuBarStatusLabel(clock: boundController.meters.clock, phase: boundController.phase)
        }
    }

    private var boundController: MeetingController {
        if appDelegate.controller !== controller {
            appDelegate.controller = controller
        }
        return controller
    }
}

/// The Meeting and Playback menus. Every shortcut has a menu item, so it can be looked up and
/// changed in System Settings → Keyboard.
private struct MeetingCommands: Commands {
    @ObservedObject var controller: MeetingController

    var body: some Commands {
        let selected = controller.selectedMeeting
        CommandMenu("Meeting") {
            Button("Add Note") { controller.deckCommands.send(.addNote) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(selected == nil)
            Divider()
            Button("Ask About This Call") { controller.deckCommands.send(.ask) }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(selected == nil)
            Button("Ask All Calls") { controller.deckCommands.send(.askAll) }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(controller.meetings.isEmpty)
            Button("Search Transcripts") { controller.deckCommands.send(.search) }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(controller.meetings.isEmpty)
            Divider()
            Button("Previous Call in List") { controller.deckCommands.send(.step(-1)) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(controller.meetings.isEmpty)
            Button("Next Call in List") { controller.deckCommands.send(.step(1)) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(controller.meetings.isEmpty)
            Divider()
            Button("Copy as Markdown") { controller.deckCommands.send(.copyMarkdown) }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(selected == nil)
            Button("Export Markdown…") { if let selected { controller.exportMarkdownFile(meeting: selected) } }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(selected == nil)
        }
        CommandMenu("Playback") {
            PlaybackCommands(controller: controller, player: controller.replay)
        }
    }
}

private struct PlaybackCommands: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var player: ReplayPlayer

    var body: some View {
        let id = controller.selectedMeetingID
        let ready = id.map(controller.canReplay) ?? false
        let isOpen = ready && player.meetingID == id
        Button(isOpen && player.isPlaying ? "Pause Audio" : "Play Audio") { if let id { controller.toggleReplay(id) } }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(!ready)
        Button("Back 15 Seconds") { player.skip(by: -15) }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(!isOpen)
        Button("Forward 15 Seconds") { player.skip(by: 15) }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(!isOpen)
        Button("Change Speed") { player.cycleRate() }
            .disabled(!ready)
    }
}

private struct MenuBarStatusLabel: View {
    @ObservedObject var clock: LiveClock
    let phase: RecordingPhase

    var body: some View {
        if phase.isRecording {
            HStack(spacing: 4) {
                Image(systemName: "record.circle.fill")
                Text(formatClock(clock.wholeSeconds))
                    .monospacedDigit()
            }
        } else if phase.isPaused {
            HStack(spacing: 4) {
                Image(systemName: "pause.circle.fill")
                Text(formatClock(clock.wholeSeconds))
                    .monospacedDigit()
            }
        } else {
            Image(systemName: "waveform")
        }
    }

    private func formatClock(_ totalSeconds: Int) -> String {
        let total = max(0, totalSeconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Headless End-to-End Pipeline Verification CLI

private final class VerificationTranscript: @unchecked Sendable {
    private let lock = NSLock()
    private var meeting = MeetingRecord(title: "Pipeline Verification Call", sourceName: "demo_call.wav")
    private var volatileCount = 0

    func append(_ event: LiveTranscriptionEvent, diarizer: VoiceDiarizer) {
        lock.withLock {
            guard event.isFinal else { volatileCount += 1; return }
            for piece in diarizer.assignSpeakers(for: event) {
                if let index = meeting.speakers.firstIndex(where: { $0.id == piece.speaker.id }) {
                    meeting.speakers[index] = piece.speaker
                } else {
                    meeting.speakers.append(piece.speaker)
                }
                for var sentence in event.sentences(in: piece) {
                    sentence.source = .liveDemo
                    meeting.segments.append(sentence)
                }
                meeting.durationSeconds = max(meeting.durationSeconds, piece.endTime)
            }
            meeting.liveNotes = MeetingNotes.updating(meeting.liveNotes, from: meeting, english: false)
        }
    }

    func snapshot() -> (MeetingRecord, Int) { lock.withLock { (meeting, volatileCount) } }
}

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

                let capture = VerificationTranscript()
                try await transcriber.start(
                    onEvent: { capture.append($0, diarizer: diarizer) },
                    onError: { err in
                        fputs("Transcription error: \(err)\n", stderr)
                    }
                )

                print("Primary transcription engine: \(transcriber.usesParakeet ? "Parakeet Ultra" : "Apple Speech")")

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
                let (meeting, volatileCount) = capture.snapshot()
                let known = meeting.speakers.filter { $0.isUnidentified != true }

                print("\n--- Live Events ---")
                print("Volatile live updates emitted: \(volatileCount)")
                print("Finalized transcript lines:    \(meeting.segments.count)")
                print("Distinct speakers recognized:  \(known.count)")
                for sp in meeting.speakers {
                    print("  • \(sp.label): \(sp.segmentCount) turns, \(String(format: "%.1fs", sp.totalSpeakingSeconds))")
                }

                print("\n--- Transcript ---")
                print(meeting.formattedTranscriptText())

                print("\n--- Summarizing (\(SummaryTemplate.default.name)) ---")
                let digest = try await summarizer.digest(meeting: meeting, systemPrompt: SummaryTemplate.default.systemPrompt,
                                                         onPartial: { _ in })
                print(digest.text)

                // The demo has seven known turns, with recurrent voices and a
                // question whose owner and deadline are only given in later lines.
                let turns = [4.0, 16.0, 29.0, 40.0, 51.0, 57.0, 68.0]
                let actual = turns.map { time in
                    meeting.segments.min { abs(($0.startTime + $0.endTime) / 2 - time)
                        < abs(($1.startTime + $1.endTime) / 2 - time) }?.speakerId
                }
                let pattern = [0, 1, 2, 0, 1, 2, 0]
                let correct = pattern.indices.filter { i in
                    guard let id = actual[i] else { return false }
                    return actual[pattern[i]] == id && known.contains { $0.id == id }
                }.count
                print("\nDemo voice assignments: \(correct)/7")
                let actions = meeting.liveNotes?.active(.action) ?? []
                let migration = actions.first { $0.currentText.localizedCaseInsensitiveContains("migration") }
                let release = actions.first { $0.currentText.localizedCaseInsensitiveContains("release notes") }
                let sentences = Set(meeting.segments.map(\.id))
                if meeting.segments.count < 12 || meeting.liveNotes?.processed != meeting.segments.count {
                    fputs("FAIL: Missing finalized demo speech or notes.\n", stderr)
                    exitCode = 2
                } else if known.count != 3 || Set(actual.prefix(3)).count != 3 || correct != 7 {
                    fputs("FAIL: Expected three distinct voices and seven correctly attributed turns.\n", stderr)
                    exitCode = 3
                } else if digest.citations.isEmpty || !digest.citations.allSatisfy({ sentences.contains($0.segmentID) })
                    || meeting.liveNotes?.active(.decision).contains(where: { $0.text.localizedCaseInsensitiveContains("dark mode") }) != true
                    || migration?.latest.owner == nil || migration?.latest.owner != release?.latest.owner
                    || migration?.latest.deadline?.contains("Wednesday") != true || release?.latest.deadline?.contains("Thursday") != true {
                    fputs("FAIL: Missing evidence, decision, task owner or deadline.\n", stderr)
                    exitCode = 4
                } else {
                    print("PASS: Transcription, voice attribution, decisions and follow-ups verified.")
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
    if Diagnostics.environment("MEETINGPONY_DISABLE_INSTANCE_LOCK") != "1" {
        let lockDirectory = MeetingStore.defaultRootDirectoryURL
        if let lock = InstanceLock.acquire(in: lockDirectory) {
            AppLifecycle.instanceLock = lock
        } else {
            if let pid = InstanceLock.holderPID(in: lockDirectory),
               let running = NSRunningApplication(processIdentifier: pid) {
                _ = running.activate()
            }
            exit(0)
        }
    }
    MeetingPonyApp.main()
}
