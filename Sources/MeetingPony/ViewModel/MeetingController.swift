import AVFoundation
import AppKit
import Combine
import Foundation
import SwiftUI
import Translation
import UniformTypeIdentifiers

enum SessionMode: Equatable {
    case liveCall(sourceName: String)
    case liveDemo
    case audioImport(fileName: String)
}

enum RecordingPhase: Equatable {
    case idle
    case starting
    case recording(SessionMode)
    case paused(SessionMode)
    case finalizing

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    var canStop: Bool { isRecording || isPaused }

    var isBusy: Bool {
        self != .idle
    }
}

enum MicSpeakerMode: String, CaseIterable, Identifiable {
    case recognizeMultiple = "Multi-Speaker Mic"
    case onlyYou = "Mic = Only You"

    var id: String { rawValue }
}

@MainActor
final class MeetingController: ObservableObject {
    // MARK: - Published State

    @Published var meetings: [MeetingRecord] = [] {
        didSet { cachedSpeakerHistory = nil }
    }
    @Published var selectedMeetingID: UUID?
    @Published var availableSources: [AudioCaptureSource] = [.allSystemAudio, .microphoneOnly]
    /// What a manual recording captures. Saved, and only ever changed by the person using the app.
    @Published var selectedSource: AudioCaptureSource = .allSystemAudio {
        didSet {
            zoomDefaults?.set(selectedSource.id, forKey: "captureSourceID")
            zoomDefaults?.set(selectedSource.name, forKey: "captureSourceName")
        }
    }
    @Published var captureMicrophone: Bool = true {
        didSet { zoomDefaults?.set(captureMicrophone, forKey: "captureMicrophone") }
    }
    @Published var micSpeakerMode: MicSpeakerMode = .recognizeMultiple
    @Published var autoRecordZoom: Bool {
        didSet {
            guard autoRecordZoom != oldValue else { return }
            zoomDefaults?.set(autoRecordZoom, forKey: "autoRecordZoom")
            updateZoomMonitoring()
        }
    }
    @Published var includeMicInZoomRecordings: Bool {
        didSet { zoomDefaults?.set(includeMicInZoomRecordings, forKey: "includeMicInZoomRecordings") }
    }
    @Published private(set) var isAutomaticZoomRecording = false
    @Published var playDemoAudioOutLoud: Bool = true
    @Published var demoSpeed: Double = 1.0

    // MARK: - Language & Live Translation State

    @Published private(set) var supportedLanguages: [SupportedSpeechLanguage] = [.englishUS]
    @Published var selectedLanguageIdentifier: String {
        didSet {
            guard selectedLanguageIdentifier != oldValue else { return }
            zoomDefaults?.set(selectedLanguageIdentifier, forKey: "transcriptionLocaleIdentifier")
            updateTranslationPackNotice()
        }
    }
    @Published var liveTranslateToEnglish: Bool {
        didSet {
            guard liveTranslateToEnglish != oldValue else { return }
            zoomDefaults?.set(liveTranslateToEnglish, forKey: "liveTranslateToEnglish")
            updateTranslationPackNotice()
        }
    }
    @Published var englishOnlyTranscript: Bool {
        didSet {
            guard englishOnlyTranscript != oldValue else { return }
            zoomDefaults?.set(englishOnlyTranscript, forKey: "englishOnlyTranscript")
        }
    }
    @Published var micUsesEnglish: Bool {
        didSet {
            guard micUsesEnglish != oldValue else { return }
            zoomDefaults?.set(micUsesEnglish, forKey: "micUsesEnglish")
        }
    }
    /// Non-nil when SwiftUI's `.translationTask` should prepare/download a language pack.
    @Published var translationDownloadConfig: TranslationSession.Configuration? = nil
    /// Source language identifier associated with `translationDownloadConfig`.
    private(set) var pendingTranslationDownloadSourceID: String? = nil
    /// Non-blocking prompt when the chosen language's translation pack needs a one-time download.
    @Published var translationPackNotice: String? = nil
    @Published private(set) var isTranslatingMeeting = false

    @Published var phase: RecordingPhase = .idle
    var isRemoteTapActive: Bool { callChannel.isCapturing }
    var isMicCaptureActive: Bool { micChannel.isCapturing }

    /// High-frequency state lives in separate objects so it doesn't re-render the whole window.
    let meters: LiveMeters
    let liveCaptions = LiveCaptions()
    var elapsedSeconds: TimeInterval { meters.elapsedSeconds }

    /// The call's (or a file's) audio, and your microphone.
    private let callChannel: AudioChannel
    private let micChannel: AudioChannel

    @Published var errorBanner: String? = nil
    @Published private(set) var recognition: SpeakerRecognition
    /// Streaming summary state, isolated so token updates don't re-render the transcript.
    let summaryJob = SummaryJob()
    /// Streaming live/recorded Q&A state, isolated so token updates only re-render the Q&A view.
    let qaJob = QAJob()

    // MARK: - Engines

    private let store: MeetingStore
    private let summarizer = MeetingSummarizer()
    private let translator: any LiveTextTranslating

    private let systemTap: any SystemAudioTapping
    private let sourceDiscovery: () -> [AudioCaptureSource]
    private let microphone: any MicrophoneCapturing
    private let fileStreamer = AudioFileStreamer()
    private var activeSource: AudioCaptureSource?
    /// The call or app audio a live recording captures (not the microphone), while recording.
    var recordingCallSource: AudioCaptureSource? {
        guard phase.isRecording, let activeSource, !activeSource.isMicrophoneOnly else { return nil }
        return activeSource
    }
    private var startTask: Task<Void, Never>?
    private let zoomDefaults: UserDefaults?
    private let zoomChanges: () -> AsyncStream<ZoomCallDetector.Change>
    private var zoomMonitor: Task<Void, Never>?

    private var segmentTranslationTail: Task<Void, Never>?
    /// Bumped when a line's original text is edited, so translations of the old wording,
    /// including ones still in flight, are discarded instead of reaching copies and exports.
    private var translationRevisions: [UUID: Int] = [:]
    private var volatileTranslationTasks: [String: Task<Void, Never>] = [:]
    private var hasNotifiedMissingPackThisSession = false

    @Published private(set) var activeMeetingID: UUID?

    init(store: MeetingStore = MeetingStore(), zoomDefaults: UserDefaults? = nil,
         systemTap: any SystemAudioTapping = CoreAudioProcessTap(),
         microphone: any MicrophoneCapturing = MicrophoneCapture(),
         zoomChanges: @escaping () -> AsyncStream<ZoomCallDetector.Change> = ZoomCallDetector.changes,
         translator: any LiveTextTranslating = AppleLiveTranslator(),
         sourceDiscovery: @escaping () -> [AudioCaptureSource] = AudioSourceDiscovery.discoverSources) {
        let meters = LiveMeters()
        self.meters = meters
        callChannel = AudioChannel(kind: .call, meter: meters.remoteAccumulator)
        micChannel = AudioChannel(kind: .microphone, meter: meters.micAccumulator)
        self.store = store
        self.systemTap = systemTap
        self.microphone = microphone
        self.sourceDiscovery = sourceDiscovery
        self.zoomChanges = zoomChanges
        self.zoomDefaults = zoomDefaults
        self.translator = translator
        autoRecordZoom = zoomDefaults?.bool(forKey: "autoRecordZoom") ?? false
        includeMicInZoomRecordings = zoomDefaults?.bool(forKey: "includeMicInZoomRecordings") ?? false
        selectedLanguageIdentifier = zoomDefaults?.string(forKey: "transcriptionLocaleIdentifier") ?? "en_US"
        if let defaults = zoomDefaults, defaults.object(forKey: "liveTranslateToEnglish") != nil {
            liveTranslateToEnglish = defaults.bool(forKey: "liveTranslateToEnglish")
        } else {
            liveTranslateToEnglish = true
        }
        englishOnlyTranscript = zoomDefaults?.bool(forKey: "englishOnlyTranscript") ?? false
        micUsesEnglish = zoomDefaults?.bool(forKey: "micUsesEnglish") ?? false
        if let defaults = zoomDefaults {
            if defaults.object(forKey: "captureMicrophone") != nil {
                captureMicrophone = defaults.bool(forKey: "captureMicrophone")
            }
            if let savedID = defaults.string(forKey: "captureSourceID"),
               let saved = AudioCaptureSource.saved(id: savedID, name: defaults.string(forKey: "captureSourceName")) {
                selectedSource = saved
            }
        }
        recognition = SpeakerRecognition(store: store.voiceProfileStore)
        errorBanner = recognition.loadError
        if autoRecordZoom, errorBanner == nil {
            // Said at every launch: any app running as this user can change the saved setting.
            errorBanner = includeMicInZoomRecordings
                ? "Automatic Zoom recording is on, including your microphone. Turn it off in the source menu."
                : "Automatic Zoom recording is on. Turn it off in the source menu."
        }
        PerfLog.shared.startMainThreadHeartbeat()
        // Download (first run only) / compile the neural speaker-recognition model in the background
        NeuralSpeakerEmbedder.shared.loadIfNeeded()
        SpeakerActivityModelStore.shared.loadIfNeeded()
        let storeRef = store
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            storeRef.flushNow()
        }
        store.onWriteFailure { [weak self] message in
            self?.errorBanner = message
        }
        let profiles = recognition.profiles
        meetings = store.loadAll().map { record in
            var m = record
            m.coalesceSpeakerTurns()
            m.resolveLegacySpeakers(profiles: profiles)
            return m
        }
        selectedMeetingID = meetings.first?.id
        refreshSources()
        updateZoomMonitoring()
        Task { [weak self] in
            await self?.refreshSupportedLanguages()
        }
    }

    deinit {
        zoomMonitor?.cancel()
        segmentTranslationTail?.cancel()
        for task in volatileTranslationTasks.values { task.cancel() }
    }

    // MARK: - Language & Translation Helpers

    var selectedLanguage: SupportedSpeechLanguage {
        if let match = supportedLanguages.first(where: { $0.id == selectedLanguageIdentifier }) {
            return match
        }
        if SupportedSpeechLanguage.isEnglishLocale(selectedLanguageIdentifier) {
            return SupportedSpeechLanguage(
                id: selectedLanguageIdentifier,
                displayName: SupportedSpeechLanguage.fullDisplayName(for: selectedLanguageIdentifier),
                shortName: SupportedSpeechLanguage.shortDisplayName(for: selectedLanguageIdentifier),
                supportsSpeechTranscriber: true,
                translationSourceIdentifier: nil,
                translationState: .alreadyEnglish
            )
        }
        return SupportedSpeechLanguage(
            id: selectedLanguageIdentifier,
            displayName: SupportedSpeechLanguage.fullDisplayName(for: selectedLanguageIdentifier),
            shortName: SupportedSpeechLanguage.shortDisplayName(for: selectedLanguageIdentifier),
            supportsSpeechTranscriber: false,
            translationSourceIdentifier: Locale(identifier: selectedLanguageIdentifier).language.minimalIdentifier,
            translationState: .needsDownload
        )
    }

    /// True when the currently configured spoken language will be live-translated to English.
    var isLiveTranslationEnabled: Bool {
        !SupportedSpeechLanguage.isEnglishLocale(selectedLanguageIdentifier) && liveTranslateToEnglish
    }

    var selectedLanguageNeedsTranslationDownload: Bool {
        isLiveTranslationEnabled && selectedLanguage.translationState == .needsDownload
    }

    func refreshSupportedLanguages() async {
        let loaded = await SpeechLanguageCatalog.loadSupportedLanguages()
        if !loaded.isEmpty {
            supportedLanguages = loaded
            if !loaded.contains(where: { $0.id == selectedLanguageIdentifier }) {
                selectedLanguageIdentifier = loaded.first(where: { $0.id == "en_US" })?.id ?? loaded[0].id
            }
        }
        updateTranslationPackNotice()
    }

    func updateTranslationPackNotice() {
        guard isLiveTranslationEnabled else {
            translationPackNotice = nil
            return
        }
        switch selectedLanguage.translationState {
        case .alreadyEnglish, .installed:
            translationPackNotice = nil
        case .needsDownload:
            translationPackNotice = "Download the \(selectedLanguage.shortName) → English translation pack for live English translation."
        case .unsupported:
            translationPackNotice = "Live speech recognition works for \(selectedLanguage.shortName), but on-device English translation isn’t available for it."
        }
    }

    /// Triggers SwiftUI's `.translationTask` to download and prepare the on-device translation pack.
    func requestTranslationPackDownload(for localeIdentifier: String? = nil) {
        let targetLocaleID = localeIdentifier ?? selectedLanguageIdentifier
        Task {
            let (sourceID, state) = await translator.availability(for: targetLocaleID)
            guard let sourceID, state == .needsDownload else {
                await refreshSupportedLanguages()
                return
            }
            pendingTranslationDownloadSourceID = sourceID
            translationDownloadConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: sourceID),
                target: SpeechLanguageCatalog.targetEnglishLanguage
            )
        }
    }

    /// Called by `MainWindowView`'s `.translationTask` modifier when macOS provides a `TranslationSession`.
    func handleTranslationTaskSession(_ session: TranslationSession) async {
        guard pendingTranslationDownloadSourceID != nil else { return }
        defer {
            pendingTranslationDownloadSourceID = nil
            translationDownloadConfig = nil
        }
        do {
            try await session.prepareTranslation()
            if let appleTranslator = translator as? AppleLiveTranslator {
                await appleTranslator.invalidateSessions()
            }
            await refreshSupportedLanguages()
            translationPackNotice = nil
            if let meetingID = selectedMeetingID {
                await translateUntranslatedSegments(in: meetingID)
            }
        } catch {
            // User may have canceled the system download sheet; refresh status without intrusive error.
            await refreshSupportedLanguages()
        }
    }

    /// Translates any untranslated segments in an existing non-English meeting (e.g. after downloading a pack).
    func translateUntranslatedSegments(in meetingID: UUID) async {
        guard let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        let localeID = meetings[idx].languageIdentifier ?? selectedLanguageIdentifier
        guard !SupportedSpeechLanguage.isEnglishLocale(localeID) else { return }

        let (_, state) = await translator.availability(for: localeID)
        guard state == .installed else {
            if state == .needsDownload {
                requestTranslationPackDownload(for: localeID)
            }
            return
        }

        let targets: [(UUID, String)] = meetings[idx].segments.compactMap { seg in
            seg.hasTranslation ? nil : (seg.id, seg.text)
        }
        guard !targets.isEmpty else { return }

        isTranslatingMeeting = true
        defer { isTranslatingMeeting = false }

        for (segID, text) in targets {
            do {
                let translated = try await translator.translate(text, fromLocale: localeID)
                guard !translated.isEmpty,
                      let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
                      let sIdx = meetings[mIdx].segments.firstIndex(where: { $0.id == segID }),
                      meetings[mIdx].segments[sIdx].text == text else { continue }  // edited meanwhile
                meetings[mIdx].segments[sIdx].translatedText = translated
                meetings[mIdx].translationTargetLanguage = "en"
            } catch {
                break
            }
        }
        if let mIdx = meetings.firstIndex(where: { $0.id == meetingID }) {
            store.save(meetings[mIdx])
        }
    }

    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingID else { return nil }
        return meetings.first { $0.id == id }
    }

    // Index only when browsing, and reuse it while typing or switching speakers.
    private var cachedSpeakerHistory: SpeakerHistory?
    var speakerHistory: SpeakerHistory {
        if let cachedSpeakerHistory { return cachedSpeakerHistory }
        let history = SpeakerHistory(meetings: meetings)
        cachedSpeakerHistory = history
        return history
    }

    // MARK: - Sources & Navigation

    func refreshSources() {
        var discovered = sourceDiscovery()
        if let current = discovered.first(where: { $0.id == selectedSource.id }) {
            selectedSource = current
        } else {
            // Never widen a choice. An app that has quit or restarted stays selected and is
            // tapped by bundle ID; falling back to All System Audio would record other apps.
            let kept = selectedSource.notRunning
            discovered.append(kept)
            selectedSource = kept
        }
        availableSources = discovered
    }

    /// What a manual Start Recording captures, shown wherever one can be started.
    var captureScopeDescription: String {
        if selectedSource.isMicrophoneOnly { return "Microphone (Room)" }
        return captureMicrophone ? "\(selectedSource.name) + My Mic" : selectedSource.name
    }

    /// Removes the meeting from disk first. If that fails it stays listed and saved, and the
    /// error is shown, rather than reporting a deletion that would be undone at the next launch.
    @discardableResult
    func deleteMeeting(id: UUID) -> MeetingRecord? {
        guard activeMeetingID != id,
              let idx = meetings.firstIndex(where: { $0.id == id }) else { return nil }
        do {
            try store.delete(id: id)
        } catch {
            errorBanner = "Couldn’t delete “\(meetings[idx].title)”. It’s still saved on this Mac. \(error.localizedDescription)"
            return nil
        }
        let removed = meetings.remove(at: idx)
        if recognition.meetingID == id { recognition.beginMeeting(nil) }
        if selectedMeetingID == id {
            if idx < meetings.count {
                selectedMeetingID = meetings[idx].id
            } else {
                selectedMeetingID = meetings.last?.id
            }
        }
        return removed
    }

    func restoreMeeting(_ meeting: MeetingRecord) {
        guard !meetings.contains(where: { $0.id == meeting.id }) else { return }
        meetings.append(meeting)
        meetings.sort { $0.createdAt > $1.createdAt }
        selectedMeetingID = meeting.id
        store.save(meeting)
    }

    /// All distinct tags currently used across recordings (sorted alphabetically, case-insensitive).
    var allTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for meeting in meetings {
            for tag in meeting.tags {
                let key = tag.lowercased()
                if seen.insert(key).inserted {
                    result.append(tag)
                }
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    // MARK: - Zoom auto-recording

    private func updateZoomMonitoring() {
        zoomMonitor?.cancel()
        zoomMonitor = nil
        guard autoRecordZoom else {
            stopAutomaticZoomRecording()
            return
        }
        let changes = zoomChanges()
        zoomMonitor = Task { [weak self] in
            for await change in changes {
                guard !Task.isCancelled else { return }
                self?.zoomCallChanged(change)
            }
        }
    }

    private func zoomCallChanged(_ change: ZoomCallDetector.Change) {
        switch change {
        case .began:
            guard phase == .idle else { return }
            startLiveConferenceCall(source: .zoom, includeMic: includeMicInZoomRecordings, automatic: true)
        case .ended:
            stopAutomaticZoomRecording()
        }
    }

    private func stopAutomaticZoomRecording() {
        guard isAutomaticZoomRecording else { return }
        if phase == .starting {
            startTask?.cancel()
            stopLiveInputs()
        } else {
            stopRecording()
        }
    }

    // MARK: - Live Conference Call Capture

    private func beginSpeakerSession(_ id: UUID) {
        recognition.beginMeeting(id)
        callChannel.beginSession()
        micChannel.beginSession()
        liveCaptions.items = []
        cancelVolatileTranslations()
        hasNotifiedMissingPackThisSession = false
    }

    /// Starts `channel`'s recognizer for this recording. Its results arrive on the main actor.
    private func startTranscriber(on channel: AudioChannel, localeIdentifier: String, farField: Bool = false,
                                  liveDictation: Bool = true, errorPrefix: String) async throws -> LiveTranscriber {
        let transcriber = LiveTranscriber()
        channel.transcriber = transcriber
        try await transcriber.start(
            localeIdentifier: localeIdentifier,
            farField: farField,
            liveDictation: liveDictation,
            onEvent: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleTranscriptionEvent(event, on: channel)
                }
            },
            onError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.errorBanner = "\(errorPrefix): \(error.localizedDescription)"
                }
            }
        )
        return transcriber
    }

    func startLiveConferenceCall() {
        startLiveConferenceCall(source: selectedSource, includeMic: captureMicrophone, automatic: false)
    }

    /// A live recording that is still starting can be cancelled. No input is open yet.
    var canCancelStart: Bool { phase == .starting && startTask != nil }

    func cancelStart() {
        guard canCancelStart else { return }
        startTask?.cancel()
    }

    private func startLiveConferenceCall(source: AudioCaptureSource, includeMic: Bool, automatic: Bool) {
        guard phase == .idle else { return }
        errorBanner = nil
        phase = .starting
        activeSource = source
        isAutomaticZoomRecording = automatic

        startTask = Task {
            defer { startTask = nil }
            do {
                try Task.checkCancellation()
                let remoteLocale = selectedLanguageIdentifier
                let localLocale = (micUsesEnglish && !source.isMicrophoneOnly) ? "en_US" : selectedLanguageIdentifier
                let remoteWillTranslate = !SupportedSpeechLanguage.isEnglishLocale(remoteLocale) && liveTranslateToEnglish
                let localWillTranslate = !SupportedSpeechLanguage.isEnglishLocale(localLocale) && liveTranslateToEnglish
                let primaryLocale = source.isMicrophoneOnly ? localLocale : remoteLocale
                let anyTranslation = (!source.isMicrophoneOnly && remoteWillTranslate)
                    || ((source.isMicrophoneOnly || includeMic) && localWillTranslate)

                callChannel.localeIdentifier = remoteLocale
                callChannel.translatesToEnglish = remoteWillTranslate
                callChannel.segmentSource = .remoteCall
                micChannel.localeIdentifier = localLocale
                micChannel.translatesToEnglish = localWillTranslate

                let record = MeetingRecord(
                    title: (automatic ? "Zoom · " : "") + Self.shortTimestamp(),
                    sourceName: source.name,
                    languageIdentifier: primaryLocale,
                    translationTargetLanguage: anyTranslation ? "en" : nil
                )
                meetings.insert(record, at: 0)
                selectedMeetingID = record.id
                activeMeetingID = record.id
                store.save(record)

                await prepareSpeakerModel()
                try Task.checkCancellation()
                beginSpeakerSession(record.id)
                meters.demoProgress = nil

                // Ask for permission and prepare speech recognition before opening any input.
                // While the toolbar shows Starting… there is only Cancel, so nothing may be
                // captured yet; inputs open below with no suspension point before `.recording`.
                var micTranscriber: LiveTranscriber?
                if source.isMicrophoneOnly || includeMic {
                    let granted = await microphone.requestPermission()
                    try Task.checkCancellation()
                    if granted {
                        micTranscriber = try await startTranscriber(on: micChannel, localeIdentifier: localLocale, farField: true,
                                                                    errorPrefix: "Microphone transcription error")
                    } else if source.isMicrophoneOnly {
                        throw NSError(
                            domain: "MicrophoneCapture",
                            code: -3,
                            userInfo: [NSLocalizedDescriptionKey: "Microphone permission is required for Room / External Speakers mode. Grant access in System Settings → Privacy & Security → Microphone."]
                        )
                    } else {
                        errorBanner = "Microphone access wasn't granted, so only \(source.name) is being transcribed."
                    }
                }

                // Remote call audio, unless the user chose Microphone-Only (Room / External Speakers)
                var callTranscriber: LiveTranscriber?
                if !source.isMicrophoneOnly {
                    callTranscriber = try await startTranscriber(on: callChannel, localeIdentifier: remoteLocale,
                                                                 errorPrefix: "Remote transcription error")
                }

                try Task.checkCancellation()
                if let callTranscriber {
                    try startCallCapture(source: source, transcriber: callTranscriber)
                }
                if let micTranscriber {
                    do {
                        try startMicrophoneCapture(transcriber: micTranscriber)
                    } catch {
                        if source.isMicrophoneOnly { throw error }
                        // Finish the unused transcriber in the background: awaiting it here
                        // would leave the call tap running before Stop is available.
                        micChannel.transcriber = nil
                        Task { await micTranscriber.stopAndFinalize() }
                        errorBanner = "Microphone couldn't start (\(error.localizedDescription)); transcribing \(source.name) only."
                    }
                }
                meters.start(wallClock: true)
                phase = .recording(.liveCall(sourceName: source.name))
            } catch {
                await cleanupCaptureHardware()
                if let failedID = activeMeetingID,
                   let idx = meetings.firstIndex(where: { $0.id == failedID }),
                   meetings[idx].segments.isEmpty,
                   (try? store.delete(id: failedID)) != nil {
                    meetings.remove(at: idx)
                    selectedMeetingID = meetings.first?.id
                }
                activeMeetingID = nil
                activeSource = nil
                isAutomaticZoomRecording = false
                phase = .idle
                if !Task.isCancelled { errorBanner = error.localizedDescription }
            }
        }
    }

    private func startCallCapture(source: AudioCaptureSource, transcriber: LiveTranscriber) throws {
        let channel = callChannel
        try systemTap.start(source: source, onAudio: channel.sink(for: transcriber)) { [weak self] event in
            Task { @MainActor [weak self] in self?.captureChanged(event, on: channel) }
        }
        channel.isCapturing = true
    }

    private func startMicrophoneCapture(transcriber: LiveTranscriber) throws {
        let channel = micChannel
        try microphone.start(onAudio: channel.sink(for: transcriber)) { [weak self] event in
            Task { @MainActor [weak self] in self?.captureChanged(event, on: channel) }
        }
        channel.isCapturing = true
    }

    /// Says when an input stops delivering audio mid-recording, and clears it when audio returns.
    private func captureChanged(_ event: CaptureEvent, on channel: AudioChannel) {
        guard channel.isCapturing else { return }
        switch event {
        case .interrupted:
            let message = channel.kind == .call
                ? "Call audio stopped arriving. Meeting Pony is reconnecting to it, and the recording continues."
                : "Your microphone stopped sending audio. The recording continues, and your microphone is picked up again as soon as it’s available."
            channel.interruptionMessage = message
            errorBanner = message
        case .resumed:
            if let message = channel.interruptionMessage, errorBanner == message { errorBanner = nil }
            channel.interruptionMessage = nil
        case .switchedDevice:
            PerfLog.shared.log("MIC_SWITCHED_DEVICE")
        }
    }

    // MARK: - Live Demo Conference Call (Real Multi-Speaker Audio Pipeline)

    func startLiveDemoCall() {
        guard phase == .idle else { return }
        guard let demoURL = AudioFileStreamer.bundledDemoCallURL() else {
            errorBanner = "Bundled demo_call.wav could not be located."
            return
        }
        startAudioStreamSession(
            fileURL: demoURL,
            mode: .liveDemo,
            title: "Demo call",
            sourceName: "Demo Conference Call (3 Speakers)",
            playOutLoud: playDemoAudioOutLoud,
            speedMultiplier: demoSpeed
        )
    }

    func importAudioFile() {
        guard phase == .idle else { return }
        let panel = NSOpenPanel()
        panel.title = "Import Conference Call Recording"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .wav, .mp3, .mpeg4Audio, .aiff]

        if panel.runModal() == .OK, let url = panel.url {
            importAudioFile(at: url)
        }
    }

    func importAudioFile(at url: URL) {
        guard phase == .idle else { return }
        startAudioStreamSession(
            fileURL: url,
            mode: .audioImport(fileName: url.lastPathComponent),
            title: url.deletingPathExtension().lastPathComponent,
            sourceName: "Imported: \(url.lastPathComponent)",
            playOutLoud: false,
            speedMultiplier: 0 // Process at maximum speed
        )
    }

    private func startAudioStreamSession(
        fileURL: URL,
        mode: SessionMode,
        title: String,
        sourceName: String,
        playOutLoud: Bool,
        speedMultiplier: Double
    ) {
        errorBanner = nil
        phase = .starting

        Task {
            do {
                let sessionLocale = (mode == .liveDemo) ? "en_US" : selectedLanguageIdentifier
                let willTranslate = (mode != .liveDemo)
                    && !SupportedSpeechLanguage.isEnglishLocale(sessionLocale)
                    && liveTranslateToEnglish
                callChannel.localeIdentifier = sessionLocale
                callChannel.translatesToEnglish = willTranslate
                callChannel.segmentSource = (mode == .liveDemo) ? .liveDemo : .importedAudio
                micChannel.localeIdentifier = sessionLocale
                micChannel.translatesToEnglish = false

                let record = MeetingRecord(
                    title: title,
                    sourceName: sourceName,
                    languageIdentifier: sessionLocale,
                    translationTargetLanguage: willTranslate ? "en" : nil
                )
                meetings.insert(record, at: 0)
                selectedMeetingID = record.id
                activeMeetingID = record.id
                store.save(record)

                await prepareSpeakerModel()
                beginSpeakerSession(record.id)
                meters.demoProgress = 0

                let realTime = speedMultiplier > 0
                let transcriber = try await startTranscriber(on: callChannel, localeIdentifier: sessionLocale,
                                                             liveDictation: realTime, errorPrefix: "Transcription error")

                meters.start(wallClock: false)
                callChannel.isCapturing = true
                micChannel.isCapturing = false
                phase = .recording(mode)

                // A full-speed import reads only as far ahead as recognition and the speaker model
                // have got, so every sentence still finds its audio when it is attributed.
                let speakerModel = callChannel.diarizer
                let readAhead = realTime ? nil : ReadAheadLimit {
                    min(transcriber.finalizedThrough, speakerModel.processedThrough)
                }
                try fileStreamer.start(
                    fileURL: fileURL,
                    playAudioOutLoud: playOutLoud,
                    speedMultiplier: speedMultiplier,
                    readAhead: readAhead,
                    onAudio: callChannel.sink(for: transcriber),
                    onProgress: { [weak self] elapsed, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeMeetingID == record.id, self.phase.isRecording else { return }
                            self.meters.demoProgress = total > 0 ? min(1.0, elapsed / total) : 0
                            self.meters.elapsedSeconds = elapsed
                        }
                    },
                    onFinished: { [weak self] in
                        Task { @MainActor [weak self] in
                            guard self?.activeMeetingID == record.id else { return }
                            self?.stopRecording()
                        }
                    }
                )
            } catch {
                await cleanupCaptureHardware()
                activeMeetingID = nil
                phase = .idle
                errorBanner = error.localizedDescription
            }
        }
    }

    // MARK: - Pause, resume and stop

    func togglePause() {
        if phase.isPaused { resumeRecording() } else { pauseRecording() }
    }

    func pauseRecording() {
        guard case let .recording(mode) = phase else { return }
        phase = .paused(mode)
        meters.stop()
        switch mode {
        case .liveCall:
            stopLiveInputs()
            callChannel.transcriber?.pause()
            micChannel.transcriber?.pause()
            cancelVolatileTranslations()
            liveCaptions.items = []
        case .liveDemo, .audioImport:
            fileStreamer.pause()
            callChannel.isCapturing = false
        }
        if let m = meetings.firstIndex(where: { $0.id == activeMeetingID }) {
            meetings[m].durationSeconds = max(meetings[m].durationSeconds, elapsedSeconds)
            store.save(meetings[m])
        }
    }

    func resumeRecording() {
        guard case let .paused(mode) = phase else { return }
        switch mode {
        case .liveCall:
            guard let source = activeSource else { return }
            // Keep the analyzers and speaker clusters. Their timelines only
            // advance when buffers arrive, so the paused interval is omitted.
            do {
                if let transcriber = callChannel.transcriber {
                    transcriber.resume()
                    try startCallCapture(source: source, transcriber: transcriber)
                }
                if let transcriber = micChannel.transcriber {
                    transcriber.resume()
                    try startMicrophoneCapture(transcriber: transcriber)
                }
                errorBanner = nil
            } catch {
                stopLiveInputs()
                errorBanner = "Couldn’t resume. Recording is still paused. \(error.localizedDescription)"
                return
            }
        case .liveDemo, .audioImport:
            fileStreamer.resume()
            callChannel.isCapturing = true
        }
        meters.resume()
        phase = .recording(mode)
    }

    private func stopLiveInputs() {
        callChannel.isCapturing = false
        micChannel.isCapturing = false
        systemTap.stop()
        microphone.stop()
    }

    func stopRecording() {
        guard phase.canStop else { return }
        phase = .finalizing

        Task {
            cancelVolatileTranslations()
            await cleanupCaptureHardware()
            await drainPendingTranslations()
            liveCaptions.items = []
            let unsaved = recognition.endCapture()
            if !unsaved.isEmpty {
                errorBanner = "Not enough clear speech to remember \(ListFormatter.localizedString(byJoining: unsaved))’s voice. The name was kept for this recording."
            }

            if let meetingID = activeMeetingID,
               let idx = meetings.firstIndex(where: { $0.id == meetingID }) {
                meetings[idx].endedAt = Date()
                if meetings[idx].durationSeconds < elapsedSeconds {
                    meetings[idx].durationSeconds = elapsedSeconds
                }
                if let lastEnd = meetings[idx].segments.last?.endTime, lastEnd > meetings[idx].durationSeconds {
                    meetings[idx].durationSeconds = lastEnd
                }
                store.save(meetings[idx])
            }

            activeMeetingID = nil
            activeSource = nil
            isAutomaticZoomRecording = false
            meters.demoProgress = nil
            phase = .idle
        }
    }

    // MARK: - Summary

    func summarize(meetingID: UUID, templateName: String, systemPrompt: String) {
        guard !summaryJob.isRunning,
              let meeting = meetings.first(where: { $0.id == meetingID }) else { return }

        summaryJob.begin(meetingID: meetingID)
        let job = summaryJob
        let summarizer = self.summarizer

        Task {
            do {
                let text = try await summarizer.summarize(
                    meeting: meeting,
                    systemPrompt: systemPrompt,
                    preferEnglishTranslation: englishOnlyTranscript
                ) { partial in
                    await MainActor.run { job.text = partial }
                }
                if let idx = meetings.firstIndex(where: { $0.id == meetingID }) {
                    meetings[idx].summary = MeetingSummary(
                        text: text,
                        templateName: templateName,
                        systemPrompt: systemPrompt
                    )
                    store.save(meetings[idx])
                }
                job.finish(error: nil)
            } catch {
                job.finish(error: error.localizedDescription)
            }
        }
    }

    // MARK: - Live & Recorded Q&A

    func askQuestion(meetingID: UUID, question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !qaJob.isRunning,
              let meeting = meetings.first(where: { $0.id == meetingID }) else { return }

        let isLive = (activeMeetingID == meetingID)
        let currentCaptions = isLive ? liveCaptions.items : []
        let transcriptTime: TimeInterval? = isLive ? meters.elapsedSeconds : nil
        let recentQA = Array(meeting.qaHistory.suffix(2))

        qaJob.begin(meetingID: meetingID, question: trimmed)
        let job = qaJob
        let summarizer = self.summarizer

        Task {
            do {
                let answer = try await summarizer.answerQuestion(
                    meeting: meeting,
                    liveCaptions: currentCaptions,
                    isLive: isLive,
                    question: trimmed,
                    recentQA: recentQA,
                    preferEnglishTranslation: englishOnlyTranscript
                ) { partial in
                    await MainActor.run { job.answerText = partial }
                }
                if let idx = meetings.firstIndex(where: { $0.id == meetingID }) {
                    meetings[idx].qaHistory.append(
                        MeetingQAEntry(
                            question: trimmed,
                            answer: answer,
                            transcriptTime: transcriptTime
                        )
                    )
                    store.save(meetings[idx])
                }
                job.finish(error: nil)
            } catch {
                job.finish(error: error.localizedDescription)
            }
        }
    }

    func clearQAHistory(meetingID: UUID) {
        guard let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        meetings[idx].qaHistory.removeAll()
        if qaJob.meetingID == meetingID && !qaJob.isRunning {
            qaJob.dismissError()
        }
        store.save(meetings[idx])
    }

    // MARK: - Transcription Event Handling

    /// Results from either input's recognizer. The microphone's are first checked for echo of the
    /// call, and in "Mic = Only You" mode they all belong to you.
    private func handleTranscriptionEvent(_ event: LiveTranscriptionEvent, on channel: AudioChannel) {
        guard event.isFinal || !phase.isPaused else { return }
        let isMic = channel.kind == .microphone
        PerfLog.shared.log(String(format: "UI_APPLY %@ %@ hop=%.0fms words=%d", isMic ? "mic" : "remote", event.isFinal ? "FINAL" : "live",
                                  (PerfLog.now - event.emittedAt) * 1000, event.text.split(separator: " ").count))
        guard let meetingID = activeMeetingID,
              let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }

        if isMic {
            // Reject the mic hearing the call / video through the Mac's speakers: if system audio was
            // carrying voice during most of this mic speech, it's echo, not another person.
            let echoReason = isMicEcho(event) ? "overlaps-call-audio"
                : (event.isFinal && isEchoOfRecentRemoteSegment(text: event.text, in: meetings[idx]) ? "repeats-call-text" : nil)
            if let echoReason {
                clearLiveCaption(on: channel, through: event.utterance)
                // Counts only: dropped words never reach the transcript, so they must not reach a log file.
                PerfLog.shared.log("MIC_ECHO_DROPPED \(event.isFinal ? "FINAL" : "live") words=\(event.text.split(separator: " ").count) reason=\(echoReason)")
                return
            }
            if activeSource?.isMicrophoneOnly != true && micSpeakerMode == .onlyYou {
                recordAsYou(event, on: channel, meetingID: meetingID, inMeetingAt: idx)
                return
            }
        }

        if event.isFinal {
            attributeSpeakers(of: event, on: channel, meetingID: meetingID)
        } else {
            showLiveCaption(event, on: channel, inMeetingAt: idx)
        }
    }

    /// Splits a finished sentence between speakers on the channel's queue, then records the pieces.
    private func attributeSpeakers(of event: LiveTranscriptionEvent, on channel: AudioChannel, meetingID: UUID) {
        let diarizer = channel.diarizer
        channel.attributionQueue.async { [weak self] in
            let pieces = diarizer.assignSpeakers(for: event)
            let samples = diarizer.profileSamples(for: pieces)
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeMeetingID == meetingID,
                      let curIdx = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                for piece in pieces {
                    let speaker = channel.kind == .microphone
                        ? self.resolveMicSpeakerLabel(piece.speaker, meeting: self.meetings[curIdx])
                        : piece.speaker
                    self.upsertSpeaker(speaker, inMeetingAt: curIdx)
                    if let res = self.appendOrMergeSegment(
                        speakerId: speaker.id,
                        text: piece.text,
                        startTime: piece.startTime,
                        endTime: piece.endTime,
                        source: channel.segmentSource,
                        confidence: event.confidence,
                        inMeetingAt: curIdx
                    ), channel.translatesToEnglish {
                        self.enqueueSegmentTranslation(
                            meetingID: meetingID,
                            segmentID: res.segmentID,
                            pieceText: piece.text,
                            appendToExisting: res.appended,
                            localeIdentifier: channel.localeIdentifier
                        )
                    }
                }
                self.recognize(samples, inMeetingAt: curIdx)
                self.clearLiveCaption(on: channel, through: event.utterance)
                self.store.save(self.meetings[curIdx])
            }
        }
    }

    /// "Mic = Only You": every microphone line is yours, without asking the speaker model.
    private func recordAsYou(_ event: LiveTranscriptionEvent, on channel: AudioChannel, meetingID: UUID, inMeetingAt idx: Int) {
        let you = channel.fixedSpeaker ?? SpeakerProfile(label: "You", colorHex: SpeakerProfile.localUserColorHex, isLocalUser: true)
        channel.fixedSpeaker = you
        upsertSpeaker(you, inMeetingAt: idx)
        guard event.isFinal else {
            showLiveCaption(event, on: channel, inMeetingAt: idx, fixedSpeaker: you)
            return
        }
        if let res = appendOrMergeSegment(
            speakerId: you.id,
            text: event.text,
            startTime: event.startTime,
            endTime: event.endTime,
            source: channel.segmentSource,
            confidence: event.confidence,
            inMeetingAt: idx
        ), channel.translatesToEnglish {
            enqueueSegmentTranslation(
                meetingID: meetingID,
                segmentID: res.segmentID,
                pieceText: event.text,
                appendToExisting: res.appended,
                localeIdentifier: channel.localeIdentifier
            )
        }
        if let spIdx = meetings[idx].speakers.firstIndex(where: { $0.id == you.id }) {
            meetings[idx].speakers[spIdx].segmentCount += 1
            meetings[idx].speakers[spIdx].totalSpeakingSeconds += max(0.3, event.endTime - event.startTime)
        }
        clearLiveCaption(on: channel, through: event.utterance)
        store.save(meetings[idx])
    }

    private func clearLiveCaption(on channel: AudioChannel, through utterance: Int) {
        if liveCaptions.remove(id: channel.captionID, through: utterance) { cancelVolatileTranslation(id: channel.captionID) }
    }

    /// Publish words before waiting for speaker activity. Each sentence starts in its own
    /// provisional row until its own audio identifies a speaker, so a new person's first
    /// words never land in the previous speaker's line, even on the same channel.
    private func showLiveCaption(_ event: LiveTranscriptionEvent, on channel: AudioChannel,
                                 inMeetingAt idx: Int, fixedSpeaker: SpeakerProfile? = nil) {
        let mic = channel.kind == .microphone
        let id = channel.captionID
        let translate = channel.translatesToEnglish
        let meetingID = meetings[idx].id
        let current = liveCaptions.items.first { $0.id == id }
        // Results from the two recognizers can arrive out of order around a sentence end.
        if let current, current.utterance > event.utterance { return }
        // Keep the speaker while the recognizers trade off within one sentence.
        let previous = current?.utterance == event.utterance ? current : nil
        var caption = previous ?? VolatileCaption(
            id: id, speakerId: fixedSpeaker?.id ?? UUID(),
            speakerLabel: fixedSpeaker?.label ?? (mic ? "Microphone" : "Speaker"),
            colorHex: fixedSpeaker?.colorHex ?? VolatileCaption.provisionalColorHex,
            text: event.text, startTime: event.startTime, source: channel.segmentSource, translatesToEnglish: translate,
            utterance: event.utterance, isProvisional: fixedSpeaker == nil
        )
        caption.text = event.text
        caption.startTime = min(caption.startTime, event.startTime)
        if let speaker = meetings[idx].speaker(for: caption.speakerId) { caption.speakerLabel = speaker.label }
        liveCaptions.upsert(caption)
        if translate {
            scheduleVolatileTranslation(captionID: id, text: event.text, localeIdentifier: channel.localeIdentifier,
                                        hasExistingTranslation: caption.translatedText != nil)
        }
        guard fixedSpeaker == nil else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let model = channel.diarizer
        guard previous == nil || now - channel.lastSpeakerPredictAt >= (model.usesSpeakerActivityModel ? 0.4 : 0.9) else { return }
        channel.lastSpeakerPredictAt = now
        let utterance = event.utterance
        let start = caption.startTime, end = event.endTime
        channel.attributionQueue.async { [weak self] in
            guard let raw = model.predictLiveSpeaker(startTime: start, endTime: end) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.activeMeetingID == meetingID,
                      self.liveCaptions.items.contains(where: { $0.id == id && $0.utterance == utterance }),
                      let index = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                let speaker = mic ? self.resolveMicSpeakerLabel(raw, meeting: self.meetings[index]) : raw
                self.upsertSpeaker(speaker, inMeetingAt: index)
                let label = self.meetings[index].speaker(for: speaker.id)?.label ?? speaker.label
                self.liveCaptions.update(id: id) {
                    $0.speakerId = speaker.id
                    $0.speakerLabel = label
                    $0.colorHex = speaker.colorHex
                    $0.isProvisional = false
                }
            }
        }
    }

    /// Gives the neural speaker model a moment to finish loading (first run downloads ~30 MB).
    private func prepareSpeakerModel() async {
        guard !SpeakerActivityModelStore.shared.isReady || !NeuralSpeakerEmbedder.shared.isReady else { return }
        // Falls back to voiceprint matching automatically if the models aren't ready in time.
        async let activityModel = SpeakerActivityModelStore.shared.waitUntilReady(timeout: 25)
        async let embedder = NeuralSpeakerEmbedder.shared.waitUntilReady(timeout: 25)
        _ = await (activityModel, embedder)
    }

    /// Whether call audio was carrying voice while the mic heard this speech. Both inputs stamp
    /// their audio with its capture time, so this compares the same moments. It doesn't matter if the
    /// call tap is open right now: Pause and Stop close it first, then flush the mic's last sentence.
    private func isMicEcho(_ event: LiveTranscriptionEvent) -> Bool {
        guard activeSource?.isMicrophoneOnly == false, let mic = micChannel.transcriber,
              let callVoice = callChannel.voiceActivity,
              let end = mic.uptime(forAudioTime: event.endTime),
              let start = mic.uptime(forAudioTime: event.isFinal ? event.startTime : max(event.startTime, event.endTime - 1.5))
        else { return false }
        // Small margin: the tap hears call audio before the speakers play it and the mic picks it up.
        return callVoice.activeFraction(from: start - 0.15, to: end) >= 0.4
    }

    /// Use distinct mic labels from the first word of a call, even if the mic speaks first.
    private func resolveMicSpeakerLabel(
        _ speaker: SpeakerProfile,
        meeting: MeetingRecord
    ) -> SpeakerProfile {
        if let existing = meeting.speaker(for: speaker.id) {
            var copy = speaker
            copy.label = existing.label
            copy.colorHex = existing.colorHex
            copy.isLocalUser = existing.isLocalUser
            return copy
        }
        guard activeSource?.isMicrophoneOnly == false else { return speaker }
        var copy = speaker
        let existingLabels = Set(meeting.speakers.map(\.label))
        if !meeting.speakers.contains(where: \.isLocalUser) && !existingLabels.contains("You (Mic)") {
            copy.label = "You (Mic)"
            copy.colorHex = SpeakerProfile.localUserColorHex
            copy.isLocalUser = true
        } else {
            var n = 2
            while existingLabels.contains("Room Speaker \(n)") { n += 1 }
            copy.label = "Room Speaker \(n)"
        }
        return copy
    }

    /// Returns true if a mic-captured sentence closely duplicates a remote System Audio segment just received.
    private func isEchoOfRecentRemoteSegment(text: String, in meeting: MeetingRecord) -> Bool {
        let now = Date()
        let micWords = Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count > 2 }
        )
        guard micWords.count >= 3 else { return false }

        for seg in meeting.segments.suffix(6).reversed() where seg.source == .remoteCall {
            guard abs(now.timeIntervalSince(seg.timestamp)) <= 5.0 else { continue }
            let remoteWords = Set(
                seg.text.lowercased()
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { $0.count > 2 }
            )
            guard !remoteWords.isEmpty else { continue }
            let overlap = Double(micWords.intersection(remoteWords).count) / Double(min(micWords.count, remoteWords.count))
            if overlap >= 0.65 {
                return true
            }
        }
        return false
    }

    private func upsertSpeaker(_ speaker: SpeakerProfile, inMeetingAt idx: Int) {
        if let existingIdx = meetings[idx].speakers.firstIndex(where: { $0.id == speaker.id }) {
            // The diarizer supplies fresh statistics, while the meeting owns identity.
            let existing = meetings[idx].speakers[existingIdx]
            var updated = speaker
            updated.label = existing.label
            updated.profileLink = existing.profileLink
            if meetings[idx].speakers[existingIdx] != updated {
                meetings[idx].speakers[existingIdx] = updated
            }
        } else {
            meetings[idx].speakers.append(speaker)
        }
    }

    @discardableResult
    private func appendOrMergeSegment(
        speakerId: UUID,
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        source: AudioChannelSource,
        confidence: Double?,
        inMeetingAt idx: Int
    ) -> (segmentID: UUID, appended: Bool)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let result: (UUID, Bool)
        // One bubble per speaker turn: keep appending while the same person (on the same channel) talks
        if var last = meetings[idx].segments.last,
           last.speakerId == speakerId,
           last.source == source {
            let joiner = last.text.hasSuffix(" ") ? "" : " "
            last.text += joiner + trimmed
            last.endTime = max(last.endTime, endTime)
            meetings[idx].segments[meetings[idx].segments.count - 1] = last
            result = (last.id, true)
        } else {
            let seg = TranscriptSegment(
                speakerId: speakerId,
                text: trimmed,
                startTime: startTime,
                endTime: endTime,
                timestamp: Date(),
                source: source,
                confidence: confidence
            )
            meetings[idx].segments.append(seg)
            result = (seg.id, false)
        }

        meetings[idx].durationSeconds = max(meetings[idx].durationSeconds, endTime)
        return result
    }

    // MARK: - Live Translation Pipeline

    private func enqueueSegmentTranslation(
        meetingID: UUID,
        segmentID: UUID,
        pieceText: String,
        appendToExisting: Bool,
        localeIdentifier: String
    ) {
        let trimmed = pieceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let previous = segmentTranslationTail
        let translator = self.translator
        let revision = translationRevisions[segmentID, default: 0]
        segmentTranslationTail = Task { @MainActor [weak self] in
            if let previous { await previous.value }
            guard let self else { return }
            do {
                let translated = try await translator.translate(trimmed, fromLocale: localeIdentifier)
                guard !translated.isEmpty,
                      self.translationRevisions[segmentID, default: 0] == revision,
                      let mIdx = self.meetings.firstIndex(where: { $0.id == meetingID }),
                      let sIdx = self.meetings[mIdx].segments.firstIndex(where: { $0.id == segmentID }) else { return }

                if appendToExisting,
                   let existing = self.meetings[mIdx].segments[sIdx].translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !existing.isEmpty {
                    let joiner = existing.hasSuffix(" ") ? "" : " "
                    self.meetings[mIdx].segments[sIdx].translatedText = existing + joiner + translated
                } else {
                    self.meetings[mIdx].segments[sIdx].translatedText = translated
                }
                self.meetings[mIdx].translationTargetLanguage = "en"
                self.store.save(self.meetings[mIdx])
            } catch let err as LiveTranslationError {
                if !self.hasNotifiedMissingPackThisSession {
                    self.hasNotifiedMissingPackThisSession = true
                    self.translationPackNotice = err.localizedDescription
                }
            } catch {
                // Keep original transcript intact if translation transiently fails.
            }
        }
    }

    private func scheduleVolatileTranslation(
        captionID: String,
        text: String,
        localeIdentifier: String,
        hasExistingTranslation: Bool
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        volatileTranslationTasks[captionID]?.cancel()
        let translator = self.translator
        volatileTranslationTasks[captionID] = Task { @MainActor [weak self] in
            if hasExistingTranslation {
                try? await Task.sleep(for: .milliseconds(280))
            }
            guard !Task.isCancelled, let self else { return }
            do {
                let translated = try await translator.translate(trimmed, fromLocale: localeIdentifier)
                guard !Task.isCancelled, !translated.isEmpty else { return }
                self.liveCaptions.update(id: captionID) { caption in
                    if caption.text == text {
                        caption.translatedText = translated
                    }
                }
            } catch let err as LiveTranslationError {
                if !self.hasNotifiedMissingPackThisSession {
                    self.hasNotifiedMissingPackThisSession = true
                    self.translationPackNotice = err.localizedDescription
                }
            } catch {
                // Ignore transient errors on volatile captions.
            }
        }
    }

    private func cancelVolatileTranslation(id: String) {
        volatileTranslationTasks[id]?.cancel()
        volatileTranslationTasks.removeValue(forKey: id)
    }

    private func cancelVolatileTranslations() {
        for task in volatileTranslationTasks.values { task.cancel() }
        volatileTranslationTasks.removeAll()
    }

    func drainPendingTranslations() async {
        while let tail = segmentTranslationTail {
            await tail.value
            if segmentTranslationTail == tail {
                segmentTranslationTail = nil
                break
            }
        }
    }

    // MARK: - Speaker Profiles

    func isFixedMicSpeaker(_ id: UUID) -> Bool { micChannel.fixedSpeaker?.id == id }

    /// While recording, a speaker can be named before enough clear speech has been heard.
    func canRememberLater(meetingID: UUID, speakerID: UUID) -> Bool {
        activeMeetingID == meetingID && recognition.meetingID == meetingID
            && !isFixedMicSpeaker(speakerID) && NeuralSpeakerEmbedder.shared.isReady
    }

    private func recognize(_ samples: [UUID: VoiceEmbedding], inMeetingAt index: Int) {
        let id = meetings[index].id
        guard recognition.meetingID == id else { return }
        for (speakerID, sample) in samples {
            guard let speaker = meetings[index].speaker(for: speakerID) else { continue }
            let recognized = recognition.observe(sample, speakerID: speakerID, label: speaker.label)
            if let pendingName = recognition.pendingName(for: speakerID) {
                do {
                    if let name = try recognition.rememberPending(speakerID) {
                        applySpeakerLabel(meetingID: id, speakerID: speakerID, newLabel: name)
                    }
                } catch {
                    errorBanner = "Couldn’t remember \(pendingName)’s voice. \(error.localizedDescription)"
                }
            } else if let recognized {
                applySpeakerLabel(meetingID: id, speakerID: speakerID, newLabel: recognized)
            }
        }
    }

    func saveSpeaker(meetingID: UUID, speakerID: UUID, name: String, remember: Bool) throws {
        guard let speaker = meetings.first(where: { $0.id == meetingID })?.speaker(for: speakerID) else { return }
        if remember {
            guard recognition.meetingID == meetingID else { throw SpeakerRecognition.ProfileError.noSample }
            try recognition.remember(speakerID: speakerID, label: speaker.label, name: name,
                                     waitForSample: canRememberLater(meetingID: meetingID, speakerID: speakerID))
        } else if recognition.meetingID == meetingID {
            recognition.dismiss(speakerID)
        }
        applySpeakerLabel(meetingID: meetingID, speakerID: speakerID, newLabel: name)
    }

    func confirmSpeaker(meetingID: UUID, speakerID: UUID, profileID: UUID) throws {
        guard recognition.meetingID == meetingID,
              let speaker = meetings.first(where: { $0.id == meetingID })?.speaker(for: speakerID),
              let profile = recognition.profile(profileID) else { throw SpeakerRecognition.ProfileError.missing }
        try recognition.confirm(speakerID: speakerID, label: speaker.label, profileID: profileID)
        applySpeakerLabel(meetingID: meetingID, speakerID: speakerID, newLabel: profile.name)
    }

    func rejectSpeakerMatch(meetingID: UUID, speakerID: UUID) {
        guard recognition.meetingID == meetingID, let match = recognition.match(for: speakerID) else { return }
        recognition.dismiss(speakerID)
        if match.kind == .automatic {
            applySpeakerLabel(meetingID: meetingID, speakerID: speakerID, newLabel: match.originalLabel)
        }
    }

    /// Link an archived speaker without changing the transcript or training a voiceprint.
    func linkSpeaker(meetingID: UUID, speakerID: UUID, to profileID: UUID?) {
        guard let m = meetings.firstIndex(where: { $0.id == meetingID }),
              let s = meetings[m].speakers.firstIndex(where: { $0.id == speakerID }) else { return }
        if let profileID, recognition.profile(profileID) == nil { return }
        if recognition.meetingID == meetingID { recognition.dismiss(speakerID) }
        meetings[m].speakers[s].profileLink = profileID.map(SpeakerLink.linked) ?? .unlinked
        store.save(meetings[m])
    }

    func renameProfile(_ id: UUID, to name: String) throws {
        try recognition.rename(id, to: name)
        // Preserve pending legacy reviews across a name change and restart.
        for meeting in meetings where meeting.speakers.contains(where: { $0.profileLink == .nameOnly(id) }) {
            store.save(meeting)
        }
        checkLegacyNames(for: id)
    }

    private func checkLegacyNames(for profileID: UUID) {
        guard let profile = recognition.profile(profileID) else { return }
        for index in meetings.indices where meetings[index].speakers.contains(where: {
            $0.profileLink == nil && $0.label.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(profile.name) == .orderedSame
        }) {
            meetings[index].resolveLegacySpeakers(profiles: recognition.profiles)
        }
    }

    func mergeProfile(_ id: UUID, into target: UUID) throws {
        try recognition.merge(id, into: target)
        replaceProfileLinks(from: id, with: target)
    }

    func forgetProfile(_ id: UUID) throws {
        try recognition.forget(id)
        replaceProfileLinks(from: id, with: nil)
    }

    private func replaceProfileLinks(from id: UUID, with target: UUID?) {
        for index in meetings.indices {
            var meeting = meetings[index]
            var changed = false
            for s in meeting.speakers.indices where meeting.speakers[s].profileLink?.profileID == id {
                let nameOnly = meeting.speakers[s].profileLink == .nameOnly(id)
                meeting.speakers[s].profileLink = target.map { nameOnly ? .nameOnly($0) : .linked($0) } ?? .unlinked
                changed = true
            }
            if changed {
                meetings[index] = meeting
                store.save(meeting)
            }
        }
    }

    private func applySpeakerLabel(meetingID: UUID, speakerID: UUID, newLabel: String) {
        let cleaned = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
              let sIdx = meetings[mIdx].speakers.firstIndex(where: { $0.id == speakerID }) else { return }

        meetings[mIdx].speakers[sIdx].label = cleaned
        if recognition.meetingID == meetingID, let match = recognition.match(for: speakerID), match.kind != .suggested {
            meetings[mIdx].speakers[sIdx].profileLink = .linked(match.profileID)
            if match.kind == .confirmed { checkLegacyNames(for: match.profileID) }
        } else {
            meetings[mIdx].speakers[sIdx].profileLink = .unlinked
        }

        if activeMeetingID == meetingID {
            for channel in [callChannel, micChannel] {
                channel.diarizer.renameSpeaker(id: speakerID, newLabel: cleaned)
            }
            for c in liveCaptions.items where c.speakerId == speakerID {
                liveCaptions.update(id: c.id) { $0.speakerLabel = cleaned }
            }
        }

        store.save(meetings[mIdx])
    }

    func correctTranscript(meetingID: UUID, segmentID: UUID, replacing original: String,
                           with draft: String, editingTranslation: Bool = false, undoManager: UndoManager? = nil) {
        guard let m = meetings.firstIndex(where: { $0.id == meetingID }),
              let s = meetings[m].segments.firstIndex(where: { $0.id == segmentID }) else { return }

        if editingTranslation {
            let existing = meetings[m].segments[s].translatedText ?? ""
            let correction = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !original.isEmpty, !correction.isEmpty, correction != original,
                  existing == original || existing.hasPrefix(original + " ") else { return }
            let corrected = correction + existing.dropFirst(original.count)
            meetings[m].segments[s].translatedText = corrected
            meetings[m].editedAt = Date()
            store.save(meetings[m])

            undoManager?.registerUndo(withTarget: self) { [weak undoManager] controller in
                controller.correctTranscript(meetingID: meetingID, segmentID: segmentID,
                                             replacing: corrected, with: existing,
                                             editingTranslation: true, undoManager: undoManager)
            }
            undoManager?.setActionName("Edit Translation")
            return
        }

        guard let corrected = meetings[m].segments[s].correctedText(replacing: original, with: draft) else { return }

        let previous = meetings[m].segments[s].text
        let hadTranslation = meetings[m].segments[s].hasTranslation
        meetings[m].segments[s].text = corrected
        // The translation described the old wording. Drop it until the corrected line is
        // translated, so a failed or late translation can't put the old words back.
        translationRevisions[segmentID, default: 0] += 1
        meetings[m].segments[s].translatedText = nil
        meetings[m].editedAt = Date()
        store.save(meetings[m])

        if meetings[m].translationTargetLanguage != nil || hadTranslation,
           let localeID = meetings[m].languageIdentifier,
           !SupportedSpeechLanguage.isEnglishLocale(localeID) {
            enqueueSegmentTranslation(
                meetingID: meetingID,
                segmentID: segmentID,
                pieceText: corrected,
                appendToExisting: false,
                localeIdentifier: localeID
            )
        }

        undoManager?.registerUndo(withTarget: self) { [weak undoManager] controller in
            controller.correctTranscript(meetingID: meetingID, segmentID: segmentID,
                                         replacing: corrected, with: previous,
                                         editingTranslation: false, undoManager: undoManager)
        }
        undoManager?.setActionName("Edit Transcript")
    }

    func reassignSegment(meetingID: UUID, segmentID: UUID, newSpeakerID: UUID) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
              let segIdx = meetings[mIdx].segments.firstIndex(where: { $0.id == segmentID }) else { return }

        meetings[mIdx].segments[segIdx].speakerId = newSpeakerID
        meetings[mIdx].coalesceSpeakerTurns()
        recomputeSpeakerStats(inMeetingAt: mIdx)
        meetings[mIdx].editedAt = Date()
        store.save(meetings[mIdx])
    }

    func updateMeetingTitle(meetingID: UUID, newTitle: String) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        let cleaned = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        meetings[mIdx].title = cleaned
        store.save(meetings[mIdx])
    }

    // MARK: - Tags

    func addTags(from input: String, to meetingID: UUID) {
        let parts = input.split(whereSeparator: { $0 == "," || $0 == "\n" })
        for part in parts {
            addTag(String(part), to: meetingID)
        }
    }

    func addTag(_ raw: String, to meetingID: UUID) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "#" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        // Reuse existing casing if another meeting already uses this tag
        let canonical = allTags.first { $0.caseInsensitiveCompare(cleaned) == .orderedSame } ?? cleaned
        guard !meetings[mIdx].tags.contains(where: { $0.caseInsensitiveCompare(canonical) == .orderedSame }) else {
            return
        }
        meetings[mIdx].tags.append(canonical)
        store.save(meetings[mIdx])
    }

    func removeTag(_ tag: String, from meetingID: UUID) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        let before = meetings[mIdx].tags.count
        meetings[mIdx].tags.removeAll { $0.caseInsensitiveCompare(tag) == .orderedSame }
        if meetings[mIdx].tags.count != before {
            store.save(meetings[mIdx])
        }
    }

    func toggleTag(_ tag: String, on meetingID: UUID) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        if meetings[mIdx].tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            removeTag(tag, from: meetingID)
        } else {
            addTag(tag, to: meetingID)
        }
    }

    // MARK: - Export

    func copyMarkdownToClipboard(meeting: MeetingRecord) {
        let md = meeting.exportMarkdown(englishOnly: englishOnlyTranscript)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
    }

    func exportMarkdownFile(meeting: MeetingRecord) {
        let panel = NSSavePanel()
        panel.title = "Export Meeting Notes"
        let safeName = meeting.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safeName).md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]

        if panel.runModal() == .OK, let url = panel.url {
            do {
                try meeting.exportMarkdown(englishOnly: englishOnlyTranscript).write(to: url, atomically: true, encoding: .utf8)
            } catch {
                errorBanner = "Couldn't export: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Helpers

    private func recomputeSpeakerStats(inMeetingAt idx: Int) {
        for sIdx in meetings[idx].speakers.indices {
            let sid = meetings[idx].speakers[sIdx].id
            let segs = meetings[idx].segments.filter { $0.speakerId == sid }
            meetings[idx].speakers[sIdx].segmentCount = segs.count
            meetings[idx].speakers[sIdx].totalSpeakingSeconds = segs.reduce(0) { $0 + $1.duration }
        }
    }

    private func cleanupCaptureHardware() async {
        meters.stop()
        stopLiveInputs()
        fileStreamer.stop()
        let channels = [callChannel, micChannel]
        // Let the speaker model commit the last second of audio before the final sentences arrive
        for channel in channels { channel.diarizer.finishInput() }

        // The call first, then the microphone, whose last sentences are checked against the call.
        for channel in channels {
            if let transcriber = channel.transcriber {
                await transcriber.stopAndFinalize()
                channel.transcriber = nil
            }
        }
        for channel in channels {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                channel.attributionQueue.async { cont.resume() }
            }
        }
        await Task.yield()
        for channel in channels { channel.diarizer.discardAudio() }
    }

    private static func shortTimestamp() -> String {
        let df = DateFormatter()
        df.dateFormat = "MMM d, h:mm a"
        return df.string(from: Date())
    }
}
