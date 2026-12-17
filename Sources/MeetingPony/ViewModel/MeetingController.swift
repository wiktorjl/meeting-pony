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
    @Published var isRemoteTapActive: Bool = false
    @Published var isMicCaptureActive: Bool = false

    /// High-frequency state lives in separate objects so it doesn't re-render the whole window.
    let meters = LiveMeters()
    let liveCaptions = LiveCaptions()
    /// When call/system audio carried voice; used to reject mic pickup of the speakers (echo).
    private let remoteVoiceActivity = VoiceActivityTimeline()
    var elapsedSeconds: TimeInterval { meters.elapsedSeconds }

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
    private let diarizer = VoiceDiarizer()
    private let micDiarizer = VoiceDiarizer()
    private let diarizationQueue = DispatchQueue(label: "com.meetingpony.diarization", qos: .userInitiated)
    /// Mic attribution runs separately so waiting on one channel's speaker model never delays the other.
    private let micDiarizationQueue = DispatchQueue(label: "com.meetingpony.diarization.mic", qos: .userInitiated)

    private let systemTap: any SystemAudioTapping
    private let sourceDiscovery: () -> [AudioCaptureSource]
    private let micCapture = MicrophoneCapture()
    private let fileStreamer = AudioFileStreamer()
    private var activeSource: AudioCaptureSource?
    private var startTask: Task<Void, Never>?
    private let zoomDefaults: UserDefaults?
    private let zoomChanges: () -> AsyncStream<ZoomCallDetector.Change>
    private var zoomMonitor: Task<Void, Never>?

    private var remoteTranscriber: LiveTranscriber?
    private var localTranscriber: LiveTranscriber?
    private var activeRemoteLocaleIdentifier: String = "en_US"
    private var activeLocalLocaleIdentifier: String = "en_US"
    private var activeTranslateRemote: Bool = false
    private var activeTranslateLocal: Bool = false
    private var segmentTranslationTail: Task<Void, Never>?
    /// Bumped when a line's original text is edited, so translations of the old wording,
    /// including ones still in flight, are discarded instead of reaching copies and exports.
    private var translationRevisions: [UUID: Int] = [:]
    private var volatileTranslationTasks: [String: Task<Void, Never>] = [:]
    private var hasNotifiedMissingPackThisSession = false

    @Published private(set) var activeMeetingID: UUID?
    private var localSpeakerProfile: SpeakerProfile?
    private var cachedRemoteLiveSpeaker: SpeakerProfile?
    private var cachedMicLiveSpeaker: SpeakerProfile?
    private var lastRemoteSpeakerPredictAt: TimeInterval = 0
    private var lastMicSpeakerPredictAt: TimeInterval = 0

    init(store: MeetingStore = MeetingStore(), zoomDefaults: UserDefaults? = nil,
         systemTap: any SystemAudioTapping = CoreAudioProcessTap(),
         zoomChanges: @escaping () -> AsyncStream<ZoomCallDetector.Change> = ZoomCallDetector.changes,
         translator: any LiveTextTranslating = AppleLiveTranslator(),
         sourceDiscovery: @escaping () -> [AudioCaptureSource] = AudioSourceDiscovery.discoverSources) {
        self.store = store
        self.systemTap = systemTap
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
        diarizer.reset()
        micDiarizer.reset()
        liveCaptions.items = []
        cancelVolatileTranslations()
        hasNotifiedMissingPackThisSession = false
        localSpeakerProfile = nil
        cachedRemoteLiveSpeaker = nil
        cachedMicLiveSpeaker = nil
        lastRemoteSpeakerPredictAt = 0
        lastMicSpeakerPredictAt = 0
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

                activeRemoteLocaleIdentifier = remoteLocale
                activeLocalLocaleIdentifier = localLocale
                activeTranslateRemote = remoteWillTranslate
                activeTranslateLocal = localWillTranslate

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
                // Room / external-speaker mic acoustics are slightly softer than digital loopback
                micDiarizer.similarityThreshold = 0.855
                micDiarizer.minVoicedDurationForNewSpeaker = 1.1
                micDiarizer.labelPrefix = "Speaker"
                micDiarizer.paletteOffset = 0
                meters.demoProgress = nil

                // Ask for permission and prepare speech recognition before opening any input.
                // While the toolbar shows Starting… there is only Cancel, so nothing may be
                // captured yet; inputs open below with no suspension point before `.recording`.
                var micTranscriber: LiveTranscriber?
                if source.isMicrophoneOnly || includeMic {
                    let granted = await MicrophoneCapture.requestPermission()
                    try Task.checkCancellation()
                    if granted {
                        let lTranscriber = LiveTranscriber()
                        self.localTranscriber = lTranscriber
                        try await lTranscriber.start(
                            localeIdentifier: localLocale,
                            farField: true,
                            onEvent: { [weak self] event in
                                Task { @MainActor [weak self] in
                                    self?.handleLocalTranscriptionEvent(event)
                                }
                            },
                            onError: { [weak self] error in
                                Task { @MainActor [weak self] in
                                    self?.errorBanner = "Microphone transcription error: \(error.localizedDescription)"
                                }
                            }
                        )
                        micTranscriber = lTranscriber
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
                    let rTranscriber = LiveTranscriber()
                    self.remoteTranscriber = rTranscriber
                    try await rTranscriber.start(
                        localeIdentifier: remoteLocale,
                        onEvent: { [weak self] event in
                            Task { @MainActor [weak self] in
                                self?.handleRemoteTranscriptionEvent(event, source: .remoteCall)
                            }
                        },
                        onError: { [weak self] error in
                            Task { @MainActor [weak self] in
                                self?.errorBanner = "Remote transcription error: \(error.localizedDescription)"
                            }
                        }
                    )
                    callTranscriber = rTranscriber
                }

                try Task.checkCancellation()
                if let callTranscriber {
                    try startRemoteTap(source: source, transcriber: callTranscriber)
                }
                if let micTranscriber {
                    do {
                        try startMicrophone(transcriber: micTranscriber)
                    } catch {
                        if source.isMicrophoneOnly { throw error }
                        // Finish the unused transcriber in the background: awaiting it here
                        // would leave the call tap running before Stop is available.
                        self.localTranscriber = nil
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

    private func startRemoteTap(source: AudioCaptureSource, transcriber: LiveTranscriber) throws {
        let remoteMeter = meters.remoteAccumulator
        remoteVoiceActivity.reset()
        try systemTap.start(source: source) { [diarizer, remoteVoiceActivity] buffer, level in
            remoteMeter.push(level)
            if level > 0.28 { remoteVoiceActivity.markActive(at: ProcessInfo.processInfo.systemUptime) }
            transcriber.appendBuffer(buffer)
            diarizer.appendAudio(buffer)
        }
        isRemoteTapActive = true
    }

    private func startMicrophone(transcriber: LiveTranscriber) throws {
        let micMeter = meters.micAccumulator
        try micCapture.start { [micDiarizer] buffer, level in
            micMeter.push(level)
            transcriber.appendBuffer(buffer)
            micDiarizer.appendAudio(buffer)
        }
        isMicCaptureActive = true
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
                activeRemoteLocaleIdentifier = sessionLocale
                activeLocalLocaleIdentifier = sessionLocale
                activeTranslateRemote = willTranslate
                activeTranslateLocal = false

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

                let channelSource: AudioChannelSource = (mode == .liveDemo) ? .liveDemo : .importedAudio
                let rTranscriber = LiveTranscriber()
                self.remoteTranscriber = rTranscriber
                try await rTranscriber.start(
                    localeIdentifier: sessionLocale,
                    onEvent: { [weak self] event in
                        Task { @MainActor [weak self] in
                            self?.handleRemoteTranscriptionEvent(event, source: channelSource)
                        }
                    },
                    onError: { [weak self] error in
                        Task { @MainActor [weak self] in
                            self?.errorBanner = "Transcription error: \(error.localizedDescription)"
                        }
                    }
                )

                meters.start(wallClock: false)
                isRemoteTapActive = true
                isMicCaptureActive = false
                phase = .recording(mode)

                let activeDiarizer = self.diarizer
                let remoteMeter = meters.remoteAccumulator
                try fileStreamer.start(
                    fileURL: fileURL,
                    playAudioOutLoud: playOutLoud,
                    speedMultiplier: speedMultiplier,
                    onBuffer: { buffer, level in
                        remoteMeter.push(level)
                        rTranscriber.appendBuffer(buffer)
                        activeDiarizer.appendAudio(buffer)
                    },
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
            remoteTranscriber?.pause()
            localTranscriber?.pause()
            cancelVolatileTranslations()
            liveCaptions.items = []
        case .liveDemo, .audioImport:
            fileStreamer.pause()
            isRemoteTapActive = false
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
                if let remoteTranscriber {
                    remoteTranscriber.resume()
                    try startRemoteTap(source: source, transcriber: remoteTranscriber)
                }
                if let localTranscriber {
                    localTranscriber.resume()
                    try startMicrophone(transcriber: localTranscriber)
                }
                errorBanner = nil
            } catch {
                stopLiveInputs()
                errorBanner = "Couldn’t resume. Recording is still paused. \(error.localizedDescription)"
                return
            }
        case .liveDemo, .audioImport:
            fileStreamer.resume()
            isRemoteTapActive = true
        }
        meters.resume()
        phase = .recording(mode)
    }

    private func stopLiveInputs() {
        isRemoteTapActive = false
        isMicCaptureActive = false
        systemTap.stop()
        micCapture.stop()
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

    private func handleRemoteTranscriptionEvent(_ event: LiveTranscriptionEvent, source: AudioChannelSource) {
        guard event.isFinal || !phase.isPaused else { return }
        PerfLog.shared.log(String(format: "UI_APPLY remote %@ hop=%.0fms words=%d", event.isFinal ? "FINAL" : "live", (PerfLog.now - event.emittedAt) * 1000, event.text.split(separator: " ").count))
        guard let meetingID = activeMeetingID,
              let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }

        if event.isFinal {
            let activeDiarizer = self.diarizer
            diarizationQueue.async { [weak self] in
                let pieces = activeDiarizer.assignSpeakers(for: event)
                let samples = activeDiarizer.profileSamples(for: pieces)
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeMeetingID == meetingID,
                          let curIdx = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                    for piece in pieces {
                        self.upsertSpeaker(piece.speaker, inMeetingAt: curIdx)
                        if let res = self.appendOrMergeSegment(
                            speakerId: piece.speaker.id,
                            text: piece.text,
                            startTime: piece.startTime,
                            endTime: piece.endTime,
                            source: source,
                            confidence: event.confidence,
                            inMeetingAt: curIdx
                        ), self.activeTranslateRemote {
                            self.enqueueSegmentTranslation(
                                meetingID: meetingID,
                                segmentID: res.segmentID,
                                pieceText: piece.text,
                                appendToExisting: res.appended,
                                localeIdentifier: self.activeRemoteLocaleIdentifier
                            )
                        }
                    }
                    self.recognize(samples, inMeetingAt: curIdx)
                    if let last = pieces.last { self.cachedRemoteLiveSpeaker = last.speaker }
                    self.cancelVolatileTranslation(id: "remote")
                    self.liveCaptions.remove(id: "remote")
                    self.store.save(self.meetings[curIdx])
                }
            }
        } else {
            // Update live text IMMEDIATELY on @MainActor (<0.1ms), refresh voiceprint off-main-thread every ~0.9s
            let displaySpeaker = cachedRemoteLiveSpeaker
                ?? meetings[idx].speakers.first(where: { !$0.isLocalUser })
                ?? SpeakerProfile(label: "Speaker 1", colorHex: SpeakerProfile.palette[0])
            let existingTranslation = liveCaptions.items.first { $0.id == "remote" }?.translatedText

            let caption = VolatileCaption(
                id: "remote",
                speakerId: displaySpeaker.id,
                speakerLabel: meetings[idx].speaker(for: displaySpeaker.id)?.label ?? displaySpeaker.label,
                colorHex: displaySpeaker.colorHex,
                text: event.text,
                translatedText: activeTranslateRemote ? existingTranslation : nil,
                startTime: event.startTime,
                source: source
            )
            liveCaptions.upsert(caption)
            if activeTranslateRemote {
                scheduleVolatileTranslation(
                    captionID: "remote",
                    text: event.text,
                    localeIdentifier: activeRemoteLocaleIdentifier,
                    hasExistingTranslation: existingTranslation != nil
                )
            }

            let now = ProcessInfo.processInfo.systemUptime
            if now - lastRemoteSpeakerPredictAt >= 0.9 {
                lastRemoteSpeakerPredictAt = now
                let activeDiarizer = self.diarizer
                diarizationQueue.async { [weak self] in
                    let predicted = activeDiarizer.predictLiveSpeaker(startTime: event.startTime, endTime: event.endTime)
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeMeetingID == meetingID,
                              let curIdx = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                        self.cachedRemoteLiveSpeaker = predicted
                        self.upsertSpeaker(predicted, inMeetingAt: curIdx)
                        let predictedLabel = self.meetings[curIdx].speaker(for: predicted.id)?.label ?? predicted.label
                        self.liveCaptions.update(id: "remote") {
                            $0.speakerId = predicted.id
                            $0.speakerLabel = predictedLabel
                            $0.colorHex = predicted.colorHex
                        }
                    }
                }
            }
        }
    }

    private func handleLocalTranscriptionEvent(_ event: LiveTranscriptionEvent) {
        guard event.isFinal || !phase.isPaused else { return }
        PerfLog.shared.log(String(format: "UI_APPLY mic %@ hop=%.0fms words=%d", event.isFinal ? "FINAL" : "live", (PerfLog.now - event.emittedAt) * 1000, event.text.split(separator: " ").count))
        guard let meetingID = activeMeetingID,
              let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }

        // Reject the mic hearing the call / video through the Mac's speakers: if system audio was
        // carrying voice during most of this mic speech, it's echo, not another person.
        let echoReason = isMicEcho(event) ? "overlaps-call-audio"
            : (event.isFinal && isEchoOfRecentRemoteSegment(text: event.text, in: meetings[idx]) ? "repeats-call-text" : nil)
        if let echoReason {
            liveCaptions.remove(id: "local")
            // Counts only: dropped words never reach the transcript, so they must not reach a log file.
            PerfLog.shared.log("MIC_ECHO_DROPPED \(event.isFinal ? "FINAL" : "live") words=\(event.text.split(separator: " ").count) reason=\(echoReason)")
            return
        }

        let shouldDiarizeMic = activeSource?.isMicrophoneOnly == true || micSpeakerMode == .recognizeMultiple
        let hasRemoteSpeech = meetings[idx].segments.contains { $0.source == .remoteCall }

        if shouldDiarizeMic {
            if event.isFinal {
                let activeMicDiarizer = self.micDiarizer
                micDiarizationQueue.async { [weak self] in
                    let pieces = activeMicDiarizer.assignSpeakers(for: event)
                    let samples = activeMicDiarizer.profileSamples(for: pieces)
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.activeMeetingID == meetingID,
                              let curIdx = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                        let hasRemote = self.meetings[curIdx].segments.contains { $0.source == .remoteCall }
                        for piece in pieces {
                            let speaker = self.resolveMicSpeakerLabel(piece.speaker, hasRemoteSpeech: hasRemote, meeting: self.meetings[curIdx])
                            self.cachedMicLiveSpeaker = speaker
                            self.upsertSpeaker(speaker, inMeetingAt: curIdx)
                            if let res = self.appendOrMergeSegment(
                                speakerId: speaker.id,
                                text: piece.text,
                                startTime: piece.startTime,
                                endTime: piece.endTime,
                                source: .localMicrophone,
                                confidence: event.confidence,
                                inMeetingAt: curIdx
                            ), self.activeTranslateLocal {
                                self.enqueueSegmentTranslation(
                                    meetingID: meetingID,
                                    segmentID: res.segmentID,
                                    pieceText: piece.text,
                                    appendToExisting: res.appended,
                                    localeIdentifier: self.activeLocalLocaleIdentifier
                                )
                            }
                        }
                        self.recognize(samples, inMeetingAt: curIdx)
                        self.cancelVolatileTranslation(id: "local")
                        self.liveCaptions.remove(id: "local")
                        self.store.save(self.meetings[curIdx])
                    }
                }
            } else {
                // Render live words IMMEDIATELY (<0.1ms) without waiting on FFT/pitch DSP
                let displaySpeaker = cachedMicLiveSpeaker
                    ?? meetings[idx].speakers.last
                    ?? SpeakerProfile(label: hasRemoteSpeech ? "You (Mic)" : "Speaker 1", colorHex: SpeakerProfile.palette[0])
                let existingTranslation = liveCaptions.items.first { $0.id == "local" }?.translatedText

                let caption = VolatileCaption(
                    id: "local",
                    speakerId: displaySpeaker.id,
                    speakerLabel: meetings[idx].speaker(for: displaySpeaker.id)?.label ?? displaySpeaker.label,
                    colorHex: displaySpeaker.colorHex,
                    text: event.text,
                    translatedText: activeTranslateLocal ? existingTranslation : nil,
                    startTime: event.startTime,
                    source: .localMicrophone
                )
                liveCaptions.upsert(caption)
                if activeTranslateLocal {
                    scheduleVolatileTranslation(
                        captionID: "local",
                        text: event.text,
                        localeIdentifier: activeLocalLocaleIdentifier,
                        hasExistingTranslation: existingTranslation != nil
                    )
                }

                let now = ProcessInfo.processInfo.systemUptime
                if now - lastMicSpeakerPredictAt >= 0.9 {
                    lastMicSpeakerPredictAt = now
                    let activeMicDiarizer = self.micDiarizer
                    micDiarizationQueue.async { [weak self] in
                        let rawPredicted = activeMicDiarizer.predictLiveSpeaker(startTime: event.startTime, endTime: event.endTime)
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.activeMeetingID == meetingID,
                                  let curIdx = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                            let hasRemote = self.meetings[curIdx].segments.contains { $0.source == .remoteCall }
                            let predicted = self.resolveMicSpeakerLabel(rawPredicted, hasRemoteSpeech: hasRemote, meeting: self.meetings[curIdx])
                            self.cachedMicLiveSpeaker = predicted
                            self.upsertSpeaker(predicted, inMeetingAt: curIdx)
                            let predictedLabel = self.meetings[curIdx].speaker(for: predicted.id)?.label ?? predicted.label
                            self.liveCaptions.update(id: "local") {
                                $0.speakerId = predicted.id
                                $0.speakerLabel = predictedLabel
                                $0.colorHex = predicted.colorHex
                            }
                        }
                    }
                }
            }
            return
        }

        // Single-speaker headset mode ("Mic = Only You")
        let youProfile: SpeakerProfile
        if let existing = localSpeakerProfile {
            youProfile = existing
        } else {
            let created = SpeakerProfile(
                label: "You",
                colorHex: SpeakerProfile.localUserColorHex,
                isLocalUser: true
            )
            localSpeakerProfile = created
            youProfile = created
        }

        upsertSpeaker(youProfile, inMeetingAt: idx)

        if event.isFinal {
            if let res = appendOrMergeSegment(
                speakerId: youProfile.id,
                text: event.text,
                startTime: event.startTime,
                endTime: event.endTime,
                source: .localMicrophone,
                confidence: event.confidence,
                inMeetingAt: idx
            ), activeTranslateLocal {
                enqueueSegmentTranslation(
                    meetingID: meetingID,
                    segmentID: res.segmentID,
                    pieceText: event.text,
                    appendToExisting: res.appended,
                    localeIdentifier: activeLocalLocaleIdentifier
                )
            }
            if let spIdx = meetings[idx].speakers.firstIndex(where: { $0.id == youProfile.id }) {
                meetings[idx].speakers[spIdx].segmentCount += 1
                meetings[idx].speakers[spIdx].totalSpeakingSeconds += max(0.3, event.endTime - event.startTime)
            }
            cancelVolatileTranslation(id: "local")
            liveCaptions.remove(id: "local")
            store.save(meetings[idx])
        } else {
            let existingTranslation = liveCaptions.items.first { $0.id == "local" }?.translatedText
            let caption = VolatileCaption(
                id: "local",
                speakerId: youProfile.id,
                speakerLabel: meetings[idx].speaker(for: youProfile.id)?.label ?? "You",
                colorHex: youProfile.colorHex,
                text: event.text,
                translatedText: activeTranslateLocal ? existingTranslation : nil,
                startTime: event.startTime,
                source: .localMicrophone
            )
            liveCaptions.upsert(caption)
            if activeTranslateLocal {
                scheduleVolatileTranslation(
                    captionID: "local",
                    text: event.text,
                    localeIdentifier: activeLocalLocaleIdentifier,
                    hasExistingTranslation: existingTranslation != nil
                )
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

    private func isMicEcho(_ event: LiveTranscriptionEvent) -> Bool {
        guard isRemoteTapActive, let mic = localTranscriber,
              let end = mic.uptime(forAudioTime: event.endTime),
              let start = mic.uptime(forAudioTime: event.isFinal ? event.startTime : max(event.startTime, event.endTime - 1.5))
        else { return false }
        // Small margin for acoustic + buffering delay between the speaker output and the mic
        return remoteVoiceActivity.activeFraction(from: start - 0.15, to: end) >= 0.4
    }

    /// Avoids label collision with remote speakers when both System Audio and Mic have speech.
    private func resolveMicSpeakerLabel(
        _ speaker: SpeakerProfile,
        hasRemoteSpeech: Bool,
        meeting: MeetingRecord
    ) -> SpeakerProfile {
        if let existing = meeting.speaker(for: speaker.id) {
            var copy = speaker
            copy.label = existing.label
            copy.colorHex = existing.colorHex
            copy.isLocalUser = existing.isLocalUser
            return copy
        }
        guard hasRemoteSpeech else { return speaker }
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

    func isFixedMicSpeaker(_ id: UUID) -> Bool { localSpeakerProfile?.id == id }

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
            diarizer.renameSpeaker(id: speakerID, newLabel: cleaned)
            micDiarizer.renameSpeaker(id: speakerID, newLabel: cleaned)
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
        // Let the speaker model commit the last second of audio before the final sentences arrive
        diarizer.finishInput()
        micDiarizer.finishInput()

        if let r = remoteTranscriber {
            await r.stopAndFinalize()
            remoteTranscriber = nil
        }
        if let l = localTranscriber {
            await l.stopAndFinalize()
            localTranscriber = nil
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            diarizationQueue.async { cont.resume() }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            micDiarizationQueue.async { cont.resume() }
        }
        await Task.yield()
        diarizer.discardAudio()
        micDiarizer.discardAudio()
    }

    private static func shortTimestamp() -> String {
        let df = DateFormatter()
        df.dateFormat = "MMM d, h:mm a"
        return df.string(from: Date())
    }
}
