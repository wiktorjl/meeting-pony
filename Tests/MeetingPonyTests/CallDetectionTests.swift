import AppKit
import Foundation
import Testing
@testable import MeetingPony

private let zoom = CallApp(id: "us.zoom.xos", name: "Zoom")
private let teams = CallApp(id: "com.microsoft.teams2", name: "Microsoft Teams")
private let chrome = CallApp(id: "com.google.Chrome", name: "Google Chrome")

/// Drives a detector with a fake clock, one second at a time, the way the app's timers would.
private struct Call {
    var detector = CallDetector()
    var now: TimeInterval = 1_000
    var apps: [CallApp] = []
    var silenced: Set<String> = []
    var recording = CallDetector.Recording.idle
    /// Every prompt that appeared, in order.
    var shown: [CallDetector.Prompt] = []

    var prompt: CallDetector.Prompt? { detector.prompt }

    mutating func update() {
        let before = detector.prompt
        detector.update(apps: apps, silenced: silenced, recording: recording, now: now)
        if let prompt = detector.prompt, prompt != before { shown.append(prompt) }
    }

    mutating func wait(_ seconds: Int) {
        for _ in 0..<seconds {
            now += 1
            update()
        }
    }

    mutating func use(_ apps: CallApp..., for seconds: Int = 0) {
        self.apps = apps
        update()
        wait(seconds)
    }

    mutating func set(_ recording: CallDetector.Recording) {
        self.recording = recording
        update()
    }

    mutating func answer(accepted: Bool) throws {
        let prompt = try #require(detector.prompt)
        let wasShown = detector.answer(prompt, accepted: accepted)
        #expect(wasShown)
        update()
    }

    /// Answers Record and gets the recording going.
    mutating func record() throws {
        try answer(accepted: true)
        set(.busy)
        set(.live)
    }
}

struct CallDetectorTests {
    // MARK: Offering to record

    @Test func shortUseIsIgnored() {
        var call = Call()
        for _ in 0..<5 {
            call.use(zoom, for: 2)
            call.use(for: 2)
        }
        #expect(call.shown.isEmpty)
    }

    @Test func asksOnceAfterThreeSeconds() {
        var call = Call()
        call.use(zoom, for: 2)
        #expect(call.prompt == nil)
        call.wait(1)
        #expect(call.prompt == .record(zoom))
        call.wait(19)
        #expect(call.prompt == .record(zoom))
        call.wait(1)
        #expect(call.prompt == nil)
        call.wait(3_600)
        #expect(call.shown == [.record(zoom)])
    }

    @Test func notNowLastsUntilTheCallIsOver() throws {
        var call = Call()
        call.use(zoom, for: 3)
        try call.answer(accepted: false)
        #expect(call.prompt == nil)
        // Muting or switching devices releases the microphone for a moment.
        for gap in [1, 15, 59] {
            call.use(for: gap)
            call.use(zoom, for: 30)
        }
        #expect(call.shown.count == 1)
        call.use(for: 60)
        call.use(zoom, for: 3)
        #expect(call.shown == [.record(zoom), .record(zoom)])
    }

    @Test func releasingTheMicrophoneWithdrawsTheOffer() {
        var call = Call()
        call.use(zoom, for: 5)
        #expect(call.prompt != nil)
        call.use()
        #expect(call.prompt == nil)
    }

    /// A call app's preview often gives the microphone up just before the call opens it again.
    @Test func anUnansweredOfferComesBackOnlyOnce() {
        var call = Call()
        for _ in 0..<4 {
            call.use(zoom, for: 5)
            call.use(for: 2)
        }
        #expect(call.shown == [.record(zoom), .record(zoom)])
    }

    @Test func silencedAppsAreNeverOffered() throws {
        var call = Call()
        call.silenced = [zoom.id]
        call.use(zoom, teams, for: 3)
        #expect(call.prompt == .record(teams))
        try call.answer(accepted: false)
        call.set(.live)
        call.wait(60)
        call.use(teams, for: 30)
        #expect(call.shown == [.record(teams)])

        // Silencing the app being offered withdraws the offer, and allowing it again asks again.
        var other = Call()
        other.use(zoom, for: 5)
        other.silenced = [zoom.id]
        other.wait(30)
        #expect(other.prompt == nil && other.shown.count == 1)
        other.silenced = []
        other.wait(4)
        #expect(other.shown.count == 2)
    }

    @Test func twoAppsAreOfferedOneAtATime() throws {
        var call = Call()
        call.use(zoom, for: 1)
        call.use(zoom, chrome, for: 5)
        #expect(call.prompt == .record(zoom))
        try call.answer(accepted: false)
        #expect(call.prompt == .record(chrome))
        call.use(chrome, for: 5)
        #expect(call.prompt == .record(chrome))
        try call.answer(accepted: false)
        call.wait(60)
        #expect(call.shown == [.record(zoom), .record(chrome)])
    }

    @Test func startingARecordingAnotherWayWithdrawsTheOffer() {
        var call = Call()
        call.use(zoom, for: 5)
        call.set(.busy)
        #expect(call.prompt == nil)
        call.set(.live)
        call.wait(60)
        // The user chose to stop recording this call, so it isn't offered again.
        call.set(.busy)
        call.set(.idle)
        call.wait(60)
        #expect(call.shown == [.record(zoom)])
    }

    @Test func aCallDuringAnImportIsOfferedAfterwards() {
        var call = Call()
        call.set(.busy)
        call.use(zoom, for: 60)
        #expect(call.shown.isEmpty)
        call.set(.idle)
        #expect(call.shown == [.record(zoom)])
    }

    @Test func theNextCallIsOfferedRightAfterARecordedOne() throws {
        var call = Call()
        call.use(zoom, for: 3)
        try call.record()
        call.wait(60)
        call.use(for: 10)
        #expect(call.prompt == .callEnded(zoom))
        try call.answer(accepted: true)
        call.set(.busy)
        call.set(.idle)
        call.use(zoom, for: 3)
        #expect(call.prompt == .record(zoom))
    }

    // MARK: Offering to stop

    @Test func theEndOfACallIsOfferedOnce() throws {
        var call = Call()
        call.use(zoom, for: 3)
        try call.record()
        call.wait(60)
        call.use(for: 9)
        #expect(call.prompt == nil)
        call.wait(1)
        #expect(call.prompt == .callEnded(zoom))
        // It stays until it is answered: a forgotten recording would otherwise run on.
        call.wait(120)
        #expect(call.prompt == .callEnded(zoom))
        try call.answer(accepted: false)
        call.wait(600)
        call.use(zoom, for: 1)
        call.use(for: 60)
        #expect(call.shown == [.record(zoom), .callEnded(zoom)])
        // A new stretch on the call can end again.
        call.use(zoom, for: 10)
        call.use(for: 10)
        #expect(call.shown == [.record(zoom), .callEnded(zoom), .callEnded(zoom)])
    }

    @Test func takingTheMicrophoneAgainWithdrawsTheOfferToStop() throws {
        var call = Call()
        call.use(zoom, for: 3)
        try call.record()
        call.use(for: 12)
        #expect(call.prompt == .callEnded(zoom))
        call.use(zoom)
        #expect(call.prompt == nil)
        call.wait(60)
        #expect(call.prompt == nil)
        call.use(for: 5)
        call.use(zoom, for: 60)
        #expect(call.shown == [.record(zoom), .callEnded(zoom)])
    }

    @Test func recordingsStartedByHandFollowTheCall() {
        var call = Call()
        call.use(teams, for: 1)
        call.set(.live)
        call.wait(5)
        call.use(for: 10)
        #expect(call.shown == [.callEnded(teams)])

        // Joined after pressing REC.
        var later = Call()
        later.set(.live)
        later.wait(60)
        later.use(teams, for: 40)
        later.use(for: 10)
        #expect(later.shown == [.callEnded(teams)])

        // Dictating a few words during an in-person meeting isn't a call.
        var dictation = Call()
        dictation.set(.live)
        dictation.wait(60)
        dictation.use(chrome, for: 12)
        dictation.use(for: 60)
        #expect(dictation.shown.isEmpty)
    }

    @Test func anotherAppOnTheMicrophoneDoesNotHideTheEndOfTheAcceptedCall() throws {
        var accepted = Call()
        accepted.use(zoom, for: 1)
        accepted.use(zoom, chrome, for: 2)
        try accepted.record()
        accepted.wait(60)
        accepted.use(chrome, for: 10)
        #expect(accepted.prompt == .callEnded(zoom))

        // Started by hand, either app could be the call, so it ends when both are off the microphone.
        var byHand = Call()
        byHand.use(zoom, chrome)
        byHand.set(.live)
        byHand.wait(60)
        byHand.use(chrome, for: 30)
        #expect(byHand.prompt == nil)
        byHand.use(for: 9)
        #expect(byHand.prompt == nil)
        byHand.wait(1)
        #expect(byHand.prompt == .callEnded(chrome))
        try byHand.answer(accepted: false)
        byHand.wait(60)
        #expect(byHand.shown == [.callEnded(chrome)])
    }

    @Test func aPausedRecordingCanStillEndWithItsCall() throws {
        var call = Call()
        call.use(zoom, for: 3)
        try call.record()
        call.wait(60)
        call.set(.paused)
        call.wait(600)
        #expect(call.prompt == nil)
        call.use(for: 10)
        #expect(call.prompt == .callEnded(zoom))
        // Resuming doesn't answer the question.
        call.set(.live)
        #expect(call.prompt == .callEnded(zoom))
        #expect(call.shown.count == 2)
    }

    @Test func demosAndImportsNeverOfferToStop() {
        #expect(CallDetector.Recording(.recording(.liveDemo)) == .busy)
        #expect(CallDetector.Recording(.paused(.audioImport(fileName: "a.wav"))) == .busy)
        #expect(CallDetector.Recording(.starting) == .busy)
        #expect(CallDetector.Recording(.finalizing) == .busy)
        #expect(CallDetector.Recording(.recording(.liveCall)) == .live)
        #expect(CallDetector.Recording(.paused(.liveCall)) == .paused)
        var call = Call()
        call.set(.busy)
        call.use(zoom, for: 60)
        call.use(for: 60)
        #expect(call.shown.isEmpty)
    }

    @Test func stoppingWithdrawsTheOfferToStop() throws {
        var call = Call()
        call.use(zoom, for: 3)
        try call.record()
        call.use(for: 10)
        call.set(.busy)
        #expect(call.prompt == nil)
        let lateClick = call.detector.answer(.callEnded(zoom), accepted: true)
        #expect(!lateClick)
    }

    /// The app only wakes the detector at `nextCheck`, so every change has to fall on one.
    @Test func nextCheckCoversEveryDeadline() throws {
        var call = Call()
        func advance(_ expected: TimeInterval) {
            let next = call.detector.nextCheck(after: call.now)
            #expect(next == call.now + expected)
            call.now = next ?? call.now
            call.update()
        }
        #expect(call.detector.nextCheck(after: call.now) == nil)
        call.use(zoom)
        advance(3)
        #expect(call.prompt == .record(zoom))
        advance(20)
        #expect(call.prompt == nil && call.detector.nextCheck(after: call.now) == nil)
        call.set(.live)
        #expect(call.detector.nextCheck(after: call.now) == nil)
        call.use()
        advance(10)
        #expect(call.prompt == .callEnded(zoom))
        #expect(call.detector.nextCheck(after: call.now) == nil)
    }
}

struct CallAppTests {
    private func app(_ bundleID: String, _ path: String?, responsible: String? = nil, installed: [String: String] = [:]) -> CallApp? {
        CallApp.app(for: MicrophoneProcess(pid: 1, bundleID: bundleID, path: path, responsiblePath: responsible)) { installed[$0] }
    }

    @Test func helpersBelongToTheirApp() {
        let chromeHelper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        let installed = ["/Applications/Google Chrome.app": "com.google.Chrome", "/Users/me/Library/Application Support/discord/Discord.app": "com.hnc.Discord",
                         "/Applications/zoom.us.app": "us.zoom.xos"]
        let found = app("com.google.Chrome.helper", chromeHelper, installed: installed)
        #expect(found == chrome && found?.isBrowser == true)
        let discord = app("com.hnc.Discord.helper.Renderer",
                          "/Users/me/Library/Application Support/discord/Discord.app/Contents/Frameworks/Discord Helper (Renderer).app/Contents/MacOS/Discord Helper (Renderer)",
                          installed: installed)
        #expect(discord == CallApp(id: "com.hnc.Discord", name: "Discord") && discord?.isBrowser == false)
        #expect(app("us.zoom.xos", "/Applications/zoom.us.app/Contents/MacOS/zoom.us", installed: installed) == zoom)

        let both = [MicrophoneProcess(pid: 1, bundleID: "com.google.Chrome.helper", path: chromeHelper),
                    MicrophoneProcess(pid: 2, bundleID: "com.google.Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")]
        #expect(CallApp.apps(using: both) { installed[$0] } == [chrome])
    }

    @Test func systemHelpersAreTracedToTheAppTheyWorkFor() {
        let webKit = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
        let safari = app("com.apple.WebKit.GPU", webKit, responsible: "/Applications/Safari.app/Contents/MacOS/Safari",
                         installed: ["/Applications/Safari.app": "com.apple.Safari"])
        #expect(safari == CallApp(id: "com.apple.Safari", name: "Safari") && safari?.isBrowser == true)
        #expect(app("com.apple.WebKit.GPU", webKit) == nil)
        #expect(app("com.apple.avconferenced", "/usr/libexec/avconferenced") == .faceTime)
    }

    @Test func thingsThatAreNotCallsAreIgnored() {
        #expect(app("com.apple.CoreSpeech", "/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd") == nil)
        #expect(app("", "/usr/sbin/coreaudiod") == nil)
        #expect(app("com.example.gone", nil) == nil)
        // A command run in a terminal isn't a call in the terminal app.
        #expect(app("", "/opt/homebrew/bin/sox", responsible: "/Applications/iTerm.app/Contents/MacOS/iTerm2",
                    installed: ["/Applications/iTerm.app": "com.googlecode.iterm2"]) == nil)
        for (path, id) in ["/System/Applications/VoiceMemos.app": "com.apple.VoiceMemos",
                           "/System/Applications/QuickTime Player.app": "com.apple.QuickTimePlayerX",
                           "/System/Library/CoreServices/Siri.app": "com.apple.Siri",
                           "/Applications/OBS.app": "com.obsproject.obs-studio",
                           "/Applications/MeetingPony.app": "com.meetingpony.app"] {
            #expect(app(id, path + "/Contents/MacOS/x", installed: [path: id]) == nil)
        }
    }

    @Test func readsTheIdentifierOfAnInstalledApp() {
        #expect(CallApp.bundleIdentifier(at: "/System/Applications/FaceTime.app") == "com.apple.FaceTime")
        #expect(CallApp.bundleIdentifier(at: "/nowhere.app") == nil)
    }
}

@MainActor
struct CallWatchTests {
    private final class FakeMonitor: MicrophoneUseMonitoring, @unchecked Sendable {
        private(set) var onUpdate: (@Sendable ([MicrophoneProcess]) -> Void)?
        var processes: [MicrophoneProcess] = []
        private(set) var starts = 0
        func start(onUpdate: @escaping @Sendable ([MicrophoneProcess]) -> Void) {
            starts += 1
            self.onUpdate = onUpdate
            refresh()
        }
        func refresh() { onUpdate?(processes) }
        func stop() { onUpdate = nil }
    }

    private final class FakePresenter: CallPromptPresenting {
        var card: CallPromptCard?
        var answer: (@MainActor (CallPromptAnswer) -> Void)?
        func show(_ card: CallPromptCard, onAnswer: @escaping @MainActor (CallPromptAnswer) -> Void) {
            self.card = card
            answer = onAnswer
        }
        func hide() { card = nil }
    }

    /// No audio hardware: recording stops at the permission request.
    private final class NoAudio: SystemAudioTapping, MicrophoneCapturing {
        func requestPermission() async -> Bool { false }
        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void, onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {}
        func stop() {}
    }

    @MainActor
    private final class Setup {
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let root: URL
        let controller: MeetingController
        let monitor = FakeMonitor()
        let presenter = FakePresenter()

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            let audio = NoAudio()
            controller = MeetingController(store: MeetingStore(directoryURL: root), preferences: defaults, systemTap: audio, microphone: audio)
        }

        deinit {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        var time: TimeInterval = 1_000

        /// Moves the clock and delivers a report, as the monitor would.
        func report(_ apps: [CallApp], after seconds: TimeInterval = 0) async {
            time += seconds
            monitor.processes = apps.map { MicrophoneProcess(pid: 1, bundleID: $0.id, path: "/Applications/\($0.name).app/Contents/MacOS/x") }
            monitor.refresh()
            await settle()
        }

        func settle() async {
            for _ in 0..<3 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
        }
    }

    /// Not installed, so its identifier comes from the process.
    private let app = CallApp(id: "com.example.calls", name: "Example Calls \(UUID().uuidString)")

    private func watching() throws -> (Setup, CallWatch) {
        let setup = try Setup()
        let watch = CallWatch(controller: setup.controller, monitor: setup.monitor, presenter: setup.presenter, clock: { [unowned setup] in setup.time })
        return (setup, watch)
    }

    @Test func recordFollowsTheRecButtonAndReportsAFailedStart() async throws {
        let (setup, watch) = try watching()
        await setup.report([app])
        await setup.report([app], after: 3)
        let card = try #require(setup.presenter.card)
        #expect(card.kind == .record(app) && card.detail == nil)
        setup.controller.captureMode = .micOnly
        #expect(setup.presenter.card?.detail?.contains("Microphone Only") == true)
        #expect(setup.controller.phase == .idle && setup.controller.captureMode == .micOnly)

        setup.presenter.answer?(.accept)
        #expect(setup.controller.phase == .starting)
        #expect(setup.presenter.card == nil)
        let deadline = Date().addingTimeInterval(10)
        while setup.presenter.card == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(setup.controller.phase == .idle)
        #expect(setup.presenter.card?.kind == .notStarted)
        #expect(setup.presenter.card?.detail == setup.controller.errorBanner)
        setup.presenter.answer?(.decline)
        #expect(setup.presenter.card == nil)
        withExtendedLifetime(watch) {}
    }

    @Test func offersToStopALiveRecordingButNeverADemo() async throws {
        let (setup, watch) = try watching()
        await setup.report([app])
        setup.controller.phase = .recording(.liveDemo)
        await setup.report([app], after: 60)
        await setup.report([], after: 60)
        await setup.report([], after: 60)
        #expect(setup.presenter.card == nil)
        setup.controller.phase = .idle

        await setup.report([app])
        setup.controller.phase = .recording(.liveCall)
        await setup.report([app], after: 5)
        await setup.report([])
        await setup.report([], after: 10)
        #expect(setup.presenter.card?.kind == .callEnded(app))
        #expect(setup.presenter.card?.decline == "Keep Recording")
        setup.controller.phase = .paused(.liveCall)
        #expect(setup.presenter.card?.decline == "Keep Paused")
        #expect(setup.controller.phase.canStop)
        setup.presenter.answer?(.accept)
        #expect(setup.controller.phase == .finalizing && setup.presenter.card == nil)
        withExtendedLifetime(watch) {}
    }

    @Test func turningItOffStopsWatching() async throws {
        let (setup, watch) = try watching()
        #expect(setup.controller.offersToRecordCalls && setup.monitor.onUpdate != nil)
        await setup.report([app])
        await setup.report([app], after: 3)
        #expect(setup.presenter.card != nil)
        let late = setup.monitor.onUpdate
        setup.controller.offersToRecordCalls = false
        #expect(setup.monitor.onUpdate == nil && setup.presenter.card == nil)
        // A report already on its way changes nothing.
        late?(setup.monitor.processes)
        await setup.report([app], after: 30)
        #expect(setup.presenter.card == nil)
        setup.controller.offersToRecordCalls = true
        #expect(setup.monitor.starts == 2)
        await setup.settle()
        await setup.report([app], after: 3)
        #expect(setup.presenter.card != nil)
        withExtendedLifetime(watch) {}
    }

    @Test func settingsAreRemembered() async throws {
        let (setup, watch) = try watching()
        await setup.report([app])
        await setup.report([app], after: 3)
        setup.presenter.answer?(.silence)
        #expect(setup.presenter.card == nil && setup.controller.phase == .idle)
        #expect(setup.controller.silencedCallApps == [app])
        setup.controller.offersToRecordCalls = false

        let next = MeetingController(store: MeetingStore(directoryURL: setup.root), preferences: setup.defaults)
        #expect(!next.offersToRecordCalls && next.silencedCallApps == [app])
        next.unsilenceCallApp(app)
        let last = MeetingController(store: MeetingStore(directoryURL: setup.root), preferences: setup.defaults)
        #expect(last.silencedCallApps.isEmpty)
        withExtendedLifetime(watch) {}
    }

    @Test func releasingTheControllerStopsTheMonitor() async throws {
        let monitor = FakeMonitor()
        weak var released: MeetingController?
        do {
            let setup = try Setup()
            setup.controller.startCallDetection(monitor: monitor, presenter: setup.presenter)
            released = setup.controller
            #expect(monitor.onUpdate != nil)
        }
        let deadline = Date().addingTimeInterval(10)
        while released != nil, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil && monitor.onUpdate == nil)
    }

    @Test func wording() {
        let record = CallPromptCard(.record(zoom), captureMode: .systemAndMic, isPaused: false)
        #expect(record.title == "Zoom is using the microphone. Record this call?")
        #expect(record.accept == "Record" && record.decline == "Not Now" && record.silence == "Don’t Ask for Zoom")
        #expect(CallPromptCard(.record(chrome), captureMode: .systemAndMic, isPaused: false).title.contains("If you’re on a call"))
        #expect(CallPromptCard(.callEnded(zoom), captureMode: .systemAndMic, isPaused: false).title
            == "The call in Zoom seems to have ended. Stop recording?")
        #expect(!CallPromptCard(.callEnded(chrome), captureMode: .systemAndMic, isPaused: false).title.contains("call"))
    }

    /// Built but never shown: the prompt must not take the keyboard from a call.
    @Test func thePanelNeverTakesFocus() {
        let panel = CallPromptPanel()
        panel.setContent(CallPromptView(card: CallPromptCard(.record(zoom), captureMode: .micOnly, isPaused: false)) { _ in })
        #expect(!panel.canBecomeKey && !panel.canBecomeMain)
        #expect(panel.styleMask.contains(.nonactivatingPanel) && !panel.hidesOnDeactivate)
        #expect(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]))
        #expect(panel.frame.width == 330 && panel.frame.height > 80)
        #expect(!panel.isVisible)
    }

    /// Only reads Core Audio's process list. Nothing is captured.
    @Test func theRealMonitorReportsAndRemovesItsListeners() async {
        let monitor = MicrophoneUseMonitor()
        await withCheckedContinuation { reported in
            let once = Once { reported.resume() }
            monitor.start { _ in once.run() }
        }
        monitor.stop()
        #expect(monitor.listenedProcessCount == 0)
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?
        init(_ action: @escaping () -> Void) { self.action = action }
        func run() {
            let action = lock.withLock { defer { self.action = nil }; return self.action }
            action?()
        }
    }
}
