import AVFoundation
import AppKit
import Combine
import Foundation
import SwiftUI
import Translation
import UniformTypeIdentifiers

enum AudioCaptureMode: String, CaseIterable, Identifiable, Sendable {
    case systemAndMic
    case systemOnly
    case micOnly

    var id: String { rawValue }

    var capturesSystemAudio: Bool { self != .micOnly }
    var capturesMicrophone: Bool { self != .systemOnly }

    var description: String {
        switch self {
        case .systemAndMic: return "All System Audio + My Mic"
        case .systemOnly: return "System Audio Only"
        case .micOnly: return "Microphone Only"
        }
    }

    var shortLabel: String {
        switch self {
        case .systemAndMic: return "SYS + MIC"
        case .systemOnly: return "SYS"
        case .micOnly: return "MIC"
        }
    }

    var menuTitle: String {
        switch self {
        case .systemAndMic: return "System + Mic (Calls)"
        case .systemOnly: return "System Audio Only"
        case .micOnly: return "Microphone Only"
        }
    }

    var icon: String {
        switch self {
        case .systemAndMic: return "headphones"
        case .systemOnly: return "speaker.wave.2"
        case .micOnly: return "mic"
        }
    }

    var recordHelpText: String {
        switch self {
        case .systemAndMic:
            return "Record all system audio and your microphone, even when muted in a call (⌘R)"
        case .systemOnly:
            return "Record system audio only without opening your microphone (⌘R)"
        case .micOnly:
            return "Record your microphone only without capturing system audio (⌘R)"
        }
    }
}

enum SessionMode: Equatable {
    case liveCall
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

@MainActor
final class MeetingController: ObservableObject {
    // MARK: - Published State

    @Published var meetings: [MeetingRecord] = [] {
        didSet {
            cachedSpeakerHistory = nil
            searchContentVersion &+= 1
        }
    }
    @Published var selectedMeetingID: UUID? {
        didSet {
            if let open = replay.meetingID, open != selectedMeetingID { replay.close() }
            guard selectedMeetingID != oldValue, let id = selectedMeetingID else { return }
            guard id != activeMeetingID,
                  useOnDeviceSummaryModel,
                  summaryRefinerOverride != nil || MeetingSummarizer.unavailableReason == nil,
                  let meeting = meetings.first(where: { $0.id == id }),
                  !meeting.segments.isEmpty,
                  meeting.topicSummary?.isLocalOnly == true else { return }
            refreshSummary(for: id)
        }
    }
    @Published private(set) var searchContentVersion: Int = 0
    @Published private(set) var isLoadingArchive: Bool = false
    @Published private(set) var interruptionBanner: String? = nil
    @Published private(set) var saveErrorBanner: String? = nil
    @Published private(set) var unreadableMeetingFiles: [URL] = []
    @Published private(set) var storeDirectoryError: String? = nil

    static let currentEchoSweepVersion = 1
    @Published var captureMode: AudioCaptureMode {
        didSet {
            guard captureMode != oldValue else { return }
            preferences?.set(captureMode.rawValue, forKey: "audioCaptureMode")
        }
    }
    private(set) var activeCaptureMode: AudioCaptureMode = .systemAndMic
    var captureScopeDescription: String { captureMode.description }
    @Published var nextMeetingVocabulary = ""
    @Published private(set) var parakeetInstalled = ParakeetModel.installed
    @Published private(set) var preparingParakeet = false
    private var preparedParakeet = false
    private var sessionHasParakeet = false
    private var reviewTail: Task<Void, Never>?
    private var pendingReviews = 0
    private var vocabulary = MeetingVocabulary("")

    /// Warm up cached weights, or fetch them in the background on first use.
    /// Starting a meeting during a download uses Apple for that entire session.
    func prepareTranscriptionModel(forceRedownload: Bool = false) {
        if forceRedownload {
            preparedParakeet = false
        }
        guard !preparedParakeet, !preparingParakeet,
              forceRedownload || ParakeetModel.language(for: selectedLanguageIdentifier) != nil || micUsesEnglish else { return }
        preparingParakeet = true
        Task {
            defer { preparingParakeet = false }
            do {
                try await ParakeetModel.shared.prepare(download: true, forceRedownload: forceRedownload)
                parakeetInstalled = true
                preparedParakeet = true
            } catch {
                parakeetInstalled = false
                errorBanner = "Parakeet Ultra couldn’t load. Apple Speech is available. Retry from the language menu."
            }
        }
    }

    var transcriptionEngineLabel: String {
        let active = [callChannel.transcriber, micChannel.transcriber].compactMap { $0 }
        let count = active.filter(\.usesParakeet).count
        if count == 0 { return "Apple Speech" }
        return count == active.count ? "Parakeet Ultra" : "Parakeet Ultra + Apple Speech"
    }

    @Published var playDemoAudioOutLoud: Bool = true
    @Published var demoSpeed: Double = 1.0

    // MARK: - Language & Live Translation State

    @Published private(set) var supportedLanguages: [SupportedSpeechLanguage] = [.englishUS]
    @Published var selectedLanguageIdentifier: String {
        didSet {
            guard selectedLanguageIdentifier != oldValue else { return }
            preferences?.set(selectedLanguageIdentifier, forKey: "transcriptionLocaleIdentifier")
            updateTranslationPackNotice()
        }
    }
    @Published var liveTranslateToEnglish: Bool {
        didSet {
            guard liveTranslateToEnglish != oldValue else { return }
            preferences?.set(liveTranslateToEnglish, forKey: "liveTranslateToEnglish")
            updateTranslationPackNotice()
        }
    }
    @Published var englishOnlyTranscript: Bool {
        didSet {
            guard englishOnlyTranscript != oldValue else { return }
            preferences?.set(englishOnlyTranscript, forKey: "englishOnlyTranscript")
        }
    }
    @Published var micUsesEnglish: Bool {
        didSet {
            guard micUsesEnglish != oldValue else { return }
            preferences?.set(micUsesEnglish, forKey: "micUsesEnglish")
        }
    }
    /// Non-nil when SwiftUI's `.translationTask` should prepare/download a language pack.
    @Published var translationDownloadConfig: TranslationSession.Configuration? = nil
    /// Source language identifier associated with `translationDownloadConfig`.
    private(set) var pendingTranslationDownloadSourceID: String? = nil
    private var pendingTranslationMeetingID: UUID?
    /// Non-blocking prompt when the chosen language's translation pack needs a one-time download.
    @Published var translationPackNotice: String? = nil
    @Published private(set) var translatingMeetingIDs: Set<UUID> = []

    @Published var phase: RecordingPhase = .idle {
        didSet {
            guard phase != oldValue else { return }
            updateSummaryClock()
            // The microphone would hear the replay and transcribe it.
            if phase != .idle, replay.isPlaying { replay.pause() }
        }
    }
    var isRemoteTapActive: Bool { callChannel.isCapturing }
    var isMicCaptureActive: Bool { micChannel.isCapturing }

    /// High-frequency state lives in separate objects so it doesn't re-render the whole window.
    let meters: LiveMeters
    let liveCaptions = LiveCaptions()
    var elapsedSeconds: TimeInterval { meters.elapsedSeconds }

    /// The call's (or a file's) audio, and your microphone.
    private let callChannel: AudioChannel
    private let micChannel: AudioChannel
    private var recordingClock = RecordingClock()
    private var echoDetector: AcousticEchoDetector?
    private var playback = LivePlayback()
    private var pendingMic: [(event: LiveTranscriptionEvent, possibleEcho: Bool)] = []
    private var possibleAcousticEchoes: Set<UUID> = []
    private var committedSystemTime = 0.0
    private var activeGate: LiveInputGate?
    private var pauseTeardownTask: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var terminateObserver: NSObjectProtocol?

    @Published var errorBanner: String? = nil
    @Published private(set) var recognition: SpeakerRecognition
    /// Streaming live/recorded Q&A state, isolated so token updates only re-render the Q&A view.
    let qaJob = QAJob()
    /// Questions about every meeting. The answers quote many meetings, so they aren't saved.
    let archiveQA = ArchiveQAJob()
    /// Menu commands for the window, which owns the selected tab and keyboard focus.
    let deckCommands = PassthroughSubject<DeckCommand, Never>()

    // MARK: - Saved audio

    /// Off unless the user turns it on: Meeting Pony otherwise never writes audio to disk.
    @Published var savesAudio: Bool {
        didSet {
            guard savesAudio != oldValue else { return }
            preferences?.set(savesAudio, forKey: "saveAudioForReplay")
        }
    }
    @Published private(set) var savedAudioIDs: Set<UUID> = []
    /// Recordings whose audio is being compressed.
    @Published private(set) var preparingAudioIDs: Set<UUID> = []
    let replay = ReplayPlayer()
    let audioArchive: AudioArchive
    private var recorder: SessionAudioRecorder?

    // MARK: - Call prompts

    @Published var offersToRecordCalls: Bool {
        didSet {
            guard offersToRecordCalls != oldValue else { return }
            preferences?.set(offersToRecordCalls, forKey: "offerToRecordCalls")
        }
    }
    /// Apps the user doesn't want to be asked about, by name.
    @Published private(set) var silencedCallApps: [CallApp] {
        didSet {
            preferences?.set(Dictionary(uniqueKeysWithValues: silencedCallApps.map { ($0.id, $0.name) }), forKey: "silencedCallApps")
        }
    }
    private var callWatch: CallWatch?

    /// Starts noticing calls in other apps. Only the running app asks for this, never tests or command-line modes.
    func startCallDetection(monitor: any MicrophoneUseMonitoring = MicrophoneUseMonitor(),
                            presenter: (any CallPromptPresenting)? = nil) {
        guard callWatch == nil else { return }
        callWatch = CallWatch(controller: self, monitor: monitor, presenter: presenter ?? CallPromptPresenter())
    }

    func silenceCallApp(_ app: CallApp) {
        guard !silencedCallApps.contains(where: { $0.id == app.id }) else { return }
        silencedCallApps = Self.sortedByName(silencedCallApps + [app])
    }

    func unsilenceCallApp(_ app: CallApp) {
        silencedCallApps.removeAll { $0.id == app.id }
    }

    private static func sortedByName(_ apps: [CallApp]) -> [CallApp] {
        apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Automatic export

    /// Off until the user picks a folder.
    let automaticExport: AutomaticExport

    // MARK: - Engines

    private let store: MeetingStore
    private let summarizer = MeetingSummarizer()
    private let translator: any LiveTextTranslating

    private let systemTap: any SystemAudioTapping
    private let microphone: any MicrophoneCapturing
    private let fileStreamer = AudioFileStreamer()
    private var startTask: Task<Void, Never>?
    private let preferences: UserDefaults?

    private var segmentTranslationTail: Task<Void, Never>?
    /// Bumped when a line's original text is edited, so translations of the old wording,
    /// including ones still in flight, are discarded instead of reaching copies and exports.
    private var translationRevisions: [UUID: Int] = [:]
    private var volatileTranslationTasks: [String: Task<Void, Never>] = [:]
    private var hasNotifiedMissingPackThisSession = false

    @Published var activeMeetingID: UUID?

    init(store: MeetingStore = MeetingStore(), preferences: UserDefaults? = nil,
         systemTap: any SystemAudioTapping = CoreAudioProcessTap(),
         microphone: any MicrophoneCapturing = MicrophoneCapture(),
         translator: any LiveTextTranslating = AppleLiveTranslator(),
         loadAsync: Bool = false) {
        let meters = LiveMeters()
        self.meters = meters
        callChannel = AudioChannel(kind: .call, meter: meters.remoteAccumulator)
        micChannel = AudioChannel(kind: .microphone, meter: meters.micAccumulator)
        self.store = store
        audioArchive = AudioArchive(rootDirectoryURL: store.rootDirectoryURL)
        savesAudio = preferences?.bool(forKey: "saveAudioForReplay") ?? false
        offersToRecordCalls = preferences?.object(forKey: "offerToRecordCalls") as? Bool ?? true
        let silenced = preferences?.dictionary(forKey: "silencedCallApps") as? [String: String] ?? [:]
        silencedCallApps = Self.sortedByName(silenced.map { CallApp(id: $0.key, name: $0.value) })
        automaticExport = AutomaticExport(rootDirectoryURL: store.rootDirectoryURL, preferences: preferences)
        self.systemTap = systemTap
        self.microphone = microphone
        self.preferences = preferences
        self.translator = translator
        selectedLanguageIdentifier = preferences?.string(forKey: "transcriptionLocaleIdentifier") ?? "en_US"
        if let rawMode = preferences?.string(forKey: "audioCaptureMode"),
           let savedMode = AudioCaptureMode(rawValue: rawMode) {
            captureMode = savedMode
        } else {
            captureMode = .systemAndMic
        }
        if let defaults = preferences, defaults.object(forKey: "liveTranslateToEnglish") != nil {
            liveTranslateToEnglish = defaults.bool(forKey: "liveTranslateToEnglish")
        } else {
            liveTranslateToEnglish = true
        }
        englishOnlyTranscript = preferences?.bool(forKey: "englishOnlyTranscript") ?? false
        micUsesEnglish = preferences?.bool(forKey: "micUsesEnglish") ?? false
        recognition = SpeakerRecognition(store: store.voiceProfileStore)
        errorBanner = recognition.loadError
        saveErrorBanner = store.lastSaveError
        PerfLog.shared.startMainThreadHeartbeat()
        // Download (first run only) / compile the neural speaker-recognition model in the background
        NeuralSpeakerEmbedder.shared.loadIfNeeded()
        SpeakerActivityModelStore.shared.loadIfNeeded()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak store] _ in
            store?.flushNow()
        }
        store.onErrorStateChanged { [weak self] message in
            self?.saveErrorBanner = message
        }
        automaticExport.controller = self
        store.onSave { [weak self] in self?.automaticExport.meetingSaved($0) }
        let profiles = recognition.profiles
        let canRepairDangling = recognition.loadError == nil && !profiles.isEmpty
        if loadAsync {
            isLoadingArchive = true
            Task.detached(priority: .userInitiated) { [weak self, store] in
                let snapshot = Self.loadMeetingsSnapshot(
                    store: store,
                    profiles: profiles,
                    repairDanglingLinks: canRepairDangling
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.applyLoadedSnapshot(snapshot)
                    self.isLoadingArchive = false
                }
            }
        } else {
            let snapshot = Self.loadMeetingsSnapshot(
                store: store,
                profiles: profiles,
                repairDanglingLinks: canRepairDangling
            )
            applyLoadedSnapshot(snapshot)
        }
        Task { [weak self] in
            await self?.refreshSupportedLanguages()
        }
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
        segmentTranslationTail?.cancel()
        for task in volatileTranslationTasks.values { task.cancel() }
    }

    // MARK: - Archive Loading, Recovery & Quit Lifecycle

    private nonisolated static func loadMeetingsSnapshot(
        store: MeetingStore,
        profiles: [RememberedSpeaker],
        repairDanglingLinks: Bool
    ) -> (report: MeetingStore.LoadReport, meetings: [MeetingRecord], updatedIDs: Set<UUID>) {
        let report = store.loadAllWithReport()
        var processed: [MeetingRecord] = []
        processed.reserveCapacity(report.meetings.count)
        var updatedIDs: Set<UUID> = []

        for record in report.meetings {
            var m = record
            m.resolveLegacySpeakers(profiles: profiles)
            if m.schemaVersion <= MeetingRecord.currentSchemaVersion {
                if repairDanglingLinks, m.repairDanglingSpeakerLinks(profiles: profiles) {
                    updatedIDs.insert(m.id)
                }
                if m.echoSweepVersion != currentEchoSweepVersion {
                    if m.hidePlaybackEchoes() != nil {
                        m.liveNotes = nil
                        m.topicSummary = nil
                    }
                    m.echoSweepVersion = currentEchoSweepVersion
                    updatedIDs.insert(m.id)
                }
            }
            processed.append(m)
        }
        return (report, processed, updatedIDs)
    }

    private func applyLoadedSnapshot(
        _ snapshot: (report: MeetingStore.LoadReport, meetings: [MeetingRecord], updatedIDs: Set<UUID>)
    ) {
        unreadableMeetingFiles = snapshot.report.unreadableFiles
        storeDirectoryError = snapshot.report.directoryError
        if meetings.isEmpty {
            meetings = snapshot.meetings
        } else {
            let existingIDs = Set(meetings.map(\.id))
            let additional = snapshot.meetings.filter { !existingIDs.contains($0.id) }
            if !additional.isEmpty {
                meetings = (meetings + additional).sorted { $0.createdAt > $1.createdAt }
            }
        }
        if selectedMeetingID == nil {
            selectedMeetingID = meetings.first?.id
        }
        loadSavedAudio()
        if !snapshot.updatedIDs.isEmpty {
            for meeting in snapshot.meetings where snapshot.updatedIDs.contains(meeting.id) {
                store.save(meeting)
            }
        }
        automaticExport.resume()
    }

    func revealUnreadableMeetingsInFinder() {
        guard !unreadableMeetingFiles.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(unreadableMeetingFiles)
    }

    func dismissUnreadableMeetingsNotice() {
        unreadableMeetingFiles = []
    }

    func resetCorruptVoiceLibrary() throws {
        let previousError = recognition.loadError
        _ = try store.voiceProfileStore.quarantineCorruptLibrary()
        let activeID = recognition.meetingID
        var refreshed = SpeakerRecognition(store: store.voiceProfileStore)
        if let activeID {
            refreshed.beginMeeting(activeID)
        }
        recognition = refreshed
        if let previousError, errorBanner == previousError {
            errorBanner = nil
        }
    }

    var hasPendingFailedSaves: Bool {
        store.hasPendingFailedSaves
    }

    @discardableResult
    func flushPendingSavesForQuit() -> [UUID: Error] {
        audioArchive.emptyDeleted()
        let errors = store.flushNow()
        automaticExport.finishForQuit()
        return errors
    }

    func finishAndFlushForQuit(timeout: Duration = .seconds(8)) async -> [UUID: Error] {
        if phase == .starting {
            cancelStart()
        } else if phase.canStop {
            stopRecording()
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        // Audio that isn't compressed in time is finished on the next launch.
        while (phase != .idle || !preparingAudioIDs.isEmpty) && clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        audioArchive.emptyDeleted()
        let errors = store.flushNow()
        await automaticExport.finishForQuit(until: deadline)
        return errors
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
    func requestTranslationPackDownload(for localeIdentifier: String? = nil, meetingID: UUID? = nil) {
        let targetLocaleID = localeIdentifier ?? selectedLanguageIdentifier
        let targetMeetingID = meetingID ?? selectedMeeting.flatMap { meeting in
            meeting.languageIdentifier == targetLocaleID ? meeting.id : nil
        }
        Task {
            let (sourceID, state) = await translator.availability(for: targetLocaleID)
            guard let sourceID, state == .needsDownload else {
                await refreshSupportedLanguages()
                if state == .installed, let targetMeetingID {
                    await translateUntranslatedSegments(in: targetMeetingID)
                }
                return
            }
            pendingTranslationDownloadSourceID = sourceID
            pendingTranslationMeetingID = targetMeetingID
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
            pendingTranslationMeetingID = nil
            translationDownloadConfig = nil
        }
        do {
            try await session.prepareTranslation()
            if let appleTranslator = translator as? AppleLiveTranslator {
                await appleTranslator.invalidateSessions()
            }
            await refreshSupportedLanguages()
            if let meetingID = pendingTranslationMeetingID {
                await translateUntranslatedSegments(in: meetingID)
            }
        } catch {
            // User may have canceled the system download sheet; refresh status without intrusive error.
            await refreshSupportedLanguages()
        }
    }

    /// Translates any untranslated segments in an existing non-English meeting (e.g. after downloading a pack).
    func translateUntranslatedSegments(in meetingID: UUID) async {
        guard let initial = meetings.first(where: { $0.id == meetingID }),
              let first = initial.segments.first(where: initial.needsEnglishTranslation),
              let primaryLocale = initial.sourceLocale(for: first),
              translatingMeetingIDs.insert(meetingID).inserted else { return }
        defer { translatingMeetingIDs.remove(meetingID) }
        let (_, state) = await translator.availability(for: primaryLocale)
        guard state == .installed else {
            if state == .needsDownload {
                requestTranslationPackDownload(for: primaryLocale, meetingID: meetingID)
            } else {
                let name = SupportedSpeechLanguage.shortDisplayName(for: primaryLocale)
                errorBanner = LiveTranslationError.unsupportedLanguage(name).localizedDescription
            }
            return
        }

        // The archive can change while checking translation availability.
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let targets: [(UUID, String, String)] = meeting.segments.compactMap { seg in
            guard meeting.needsEnglishTranslation(seg), let segLocale = meeting.sourceLocale(for: seg) else { return nil }
            return (seg.id, seg.text, segLocale)
        }
        guard !targets.isEmpty else { return }

        for (segID, text, segLocale) in targets {
            do {
                let translated = try await translator.translate(text, fromLocale: segLocale)
                guard !translated.isEmpty,
                      let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
                      let sIdx = meetings[mIdx].segments.firstIndex(where: { $0.id == segID }),
                      !meetings[mIdx].segments[sIdx].hasTranslation,
                      meetings[mIdx].segments[sIdx].text == text else { continue }  // edited meanwhile
                meetings[mIdx].segments[sIdx].translatedText = translated
                meetings[mIdx].translationTargetLanguage = "en"
                meetings[mIdx].liveNotes = nil
                noteTasks.removeValue(forKey: meetingID)?.cancel()
                invalidateSummary(for: mIdx, from: sIdx)
            } catch {
                if !Task.isCancelled {
                    errorBanner = "Couldn’t finish translating “\(meeting.title)”. \(error.localizedDescription)"
                }
                break
            }
        }
        if let mIdx = meetings.firstIndex(where: { $0.id == meetingID }) {
            refreshNotes(for: meetingID, rebuild: true)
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

    // MARK: - Navigation

    @discardableResult
    func deleteMeeting(id: UUID) -> MeetingRecord? {
        deleteMeetings(ids: [id]).first
    }

    /// Publish one archive update and return only successful deletions for Undo.
    func deleteMeetings(ids: Set<UUID>) -> [MeetingRecord] {
        var kept: [MeetingRecord] = []
        var removed: [MeetingRecord] = []
        var failures: [(title: String, error: Error)] = []
        var nextIndex: Int?
        for meeting in meetings {
            let id = meeting.id
            guard id != activeMeetingID, ids.contains(id) else {
                kept.append(meeting)
                continue
            }
            do {
                try store.delete(id: id)
            } catch {
                failures.append((meeting.title, error))
                kept.append(meeting)
                continue
            }
            noteTasks.removeValue(forKey: id)?.cancel()
            summaryTasks.removeValue(forKey: id)?.task.cancel()
            pendingSummaryRefresh.remove(id)
            if qaJob.meetingID == id { cancelQuestion() }
            setAudioAside(for: id, title: meeting.title)
            if recognition.meetingID == id { recognition.beginMeeting(nil) }
            if selectedMeetingID == id { nextIndex = kept.count }
            removed.append(meeting)
        }
        if let first = failures.first {
            let subject = failures.count == 1 ? "“\(first.title)”" : "\(failures.count) transcripts"
            errorBanner = "Couldn’t delete \(subject). \(first.error.localizedDescription)"
        }
        guard !removed.isEmpty else { return [] }
        archiveQA.forget(meetings: Set(removed.map(\.id)))
        meetings = kept
        if let nextIndex {
            selectedMeetingID = nextIndex < kept.count ? kept[nextIndex].id : kept.last?.id
        }
        return removed
    }

    func restoreMeeting(_ meeting: MeetingRecord) {
        restoreMeetings([meeting], selecting: meeting.id)
    }

    func restoreMeetings(_ records: [MeetingRecord], selecting selection: UUID?) {
        var existing = Set(meetings.map(\.id))
        let restored = records.filter { existing.insert($0.id).inserted }
        guard !restored.isEmpty else { return }
        meetings = (meetings + restored).sorted { $0.createdAt > $1.createdAt }
        if let selection, restored.contains(where: { $0.id == selection }) {
            selectedMeetingID = selection
        } else if selectedMeetingID == nil {
            selectedMeetingID = meetings.first?.id
        }
        restored.forEach(store.save)
        for id in restored.map(\.id) where audioArchive.restoreDeleted(id) { savedAudioIDs.insert(id) }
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

    // MARK: - Live Conference Call Capture

    private func beginSpeakerSession(_ id: UUID) {
        sessionHasParakeet = parakeetInstalled
        vocabulary = MeetingVocabulary(nextMeetingVocabulary, names: recognition.profiles.map(\.name))
        recognition.beginMeeting(id)
        recordingClock.reset()
        playback = LivePlayback()
        committedSystemTime = 0
        pendingMic.removeAll()
        possibleAcousticEchoes.removeAll()
        callChannel.beginSession()
        micChannel.beginSession()
        updateInterruptionBanner()
        liveCaptions.items = []
        cancelVolatileTranslations()
        hasNotifiedMissingPackThisSession = false
        startSavingAudio(for: id)
    }

    /// Starts `channel`'s recognizer for this recording. Its results arrive on the main actor.
    private func startTranscriber(on channel: AudioChannel, localeIdentifier: String, farField: Bool = false,
                                  liveDictation: Bool = true, errorPrefix: String) async throws -> LiveTranscriber {
        let transcriber = LiveTranscriber()
        channel.transcriber = transcriber
        let echo = channel.kind == .microphone ? echoDetector : nil
        let session = activeMeetingID
        let pending = channel.pendingResults
        try await transcriber.start(
            localeIdentifier: localeIdentifier,
            farField: farField,
            liveDictation: liveDictation,
            hints: vocabulary.hints,
            preferParakeet: sessionHasParakeet,
            onEvent: { [weak self, weak transcriber] event in
                let echoMatch: AcousticEchoDetector.Evidence
                let from = event.isFinal ? event.startTime : max(event.startTime, event.endTime - 1.2)
                // A late final can end exactly at the resume boundary. Map
                // both endpoints using the clock for the start of its audio.
                if let echo, let start = transcriber?.uptime(forAudioTime: from) {
                    echoMatch = echo.evidence(from: start, to: start + (event.endTime - from))
                } else { echoMatch = .independent }
                pending.enter()
                Task { @MainActor [weak self] in
                    defer { pending.leave() }
                    guard let self, self.activeMeetingID == session else { return }
                    self.handleTranscriptionEvent(event, on: channel, acousticEcho: echoMatch)
                }
            },
            onError: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.activeMeetingID == session else { return }
                    self.errorBanner = "\(errorPrefix): \(error.localizedDescription)"
                }
            }
        )
        return transcriber
    }

    /// A live recording that is still starting can be cancelled. No input is open yet.
    var canCancelStart: Bool { phase == .starting && startTask != nil }

    func cancelStart() {
        guard canCancelStart else { return }
        startTask?.cancel()
    }

    func startLiveConferenceCall() {
        guard phase == .idle else { return }
        errorBanner = nil
        phase = .starting

        startTask = Task {
            defer { startTask = nil }
            do {
                let mode = captureMode
                activeCaptureMode = mode
                try Task.checkCancellation()
                if mode.capturesMicrophone {
                    let granted = await microphone.requestPermission()
                    try Task.checkCancellation()
                    guard granted else { throw MicrophoneCaptureError.permissionDenied }
                }
                let remoteLocale = selectedLanguageIdentifier
                let localLocale = (mode.capturesSystemAudio && micUsesEnglish) ? "en_US" : remoteLocale
                let remoteWillTranslate = mode.capturesSystemAudio && !SupportedSpeechLanguage.isEnglishLocale(remoteLocale) && liveTranslateToEnglish
                let localWillTranslate = mode.capturesMicrophone && !SupportedSpeechLanguage.isEnglishLocale(localLocale) && liveTranslateToEnglish
                callChannel.localeIdentifier = remoteLocale
                callChannel.translatesToEnglish = remoteWillTranslate
                callChannel.segmentSource = .remoteCall
                micChannel.localeIdentifier = localLocale
                micChannel.translatesToEnglish = localWillTranslate

                let record = MeetingRecord(
                    title: MeetingRecord.automaticTitle(for: Date()),
                    sourceName: mode.description,
                    languageIdentifier: remoteLocale,
                    translationTargetLanguage: (remoteWillTranslate || localWillTranslate) ? "en" : nil,
                    microphoneLanguageIdentifier: mode.capturesMicrophone ? localLocale : nil
                )
                meetings.insert(record, at: 0)
                selectedMeetingID = record.id
                activeMeetingID = record.id
                store.save(record)

                await prepareSpeakerModel()
                try Task.checkCancellation()
                beginSpeakerSession(record.id)
                meters.demoProgress = nil

                // Prepare enabled recognizers before opening any device. Inputs
                // open together with no suspension point before Stop is available.
                echoDetector = (mode.capturesSystemAudio && mode.capturesMicrophone) ? AcousticEchoDetector() : nil
                let mic: LiveTranscriber? = if mode.capturesMicrophone {
                    try await startTranscriber(on: micChannel, localeIdentifier: localLocale, farField: true,
                                               errorPrefix: "Microphone transcription error")
                } else { nil }
                try Task.checkCancellation()
                let system: LiveTranscriber? = if mode.capturesSystemAudio {
                    try await startTranscriber(on: callChannel, localeIdentifier: remoteLocale,
                                               errorPrefix: "System audio transcription error")
                } else { nil }
                try Task.checkCancellation()
                try await startLiveInputs(system: system, mic: mic)
                nextMeetingVocabulary = ""
                meters.start(wallClock: true, trackRemote: mode.capturesSystemAudio, trackMicSilence: mode.capturesMicrophone)
                phase = .recording(.liveCall)
            } catch {
                await cleanupCaptureHardware()
                if let failedID = activeMeetingID,
                   let idx = meetings.firstIndex(where: { $0.id == failedID }),
                   meetings[idx].segments.isEmpty, meetings[idx].userNotes.isEmpty,
                   (try? store.delete(id: failedID)) != nil {
                    meetings.remove(at: idx)
                    selectedMeetingID = meetings.first?.id
                }
                await recorder?.discard()
                recorder = nil
                activeMeetingID = nil
                phase = .idle
                if !Task.isCancelled { errorBanner = error.localizedDescription }
            }
        }
    }

    /// The active inputs are one recording. A partial start also releases any already-opened device.
    private func startLiveInputs(system: LiveTranscriber?, mic: LiveTranscriber?) async throws {
        let call = callChannel, local = micChannel
        let gate = LiveInputGate()
        let clock = recordingClock
        do {
            if let system {
                try await systemTap.startAsync(onAudio: gate.whenActive(call.sink(for: system, echo: echoDetector, clock: clock, recorder: recorder))) { [weak self] event in
                    Task { @MainActor [weak self] in self?.captureChanged(event, on: call, gate: gate) }
                }
                call.isCapturing = true
            }
            try Task.checkCancellation()
            if let mic {
                try await microphone.startAsync(onAudio: gate.whenActive(local.sink(for: mic, echo: echoDetector, clock: clock, recorder: recorder))) { [weak self] event in
                    Task { @MainActor [weak self] in self?.captureChanged(event, on: local, gate: gate) }
                }
                local.isCapturing = true
            }
            try Task.checkCancellation()
            activeGate = gate
            clock.open(at: ProcessInfo.processInfo.systemUptime)
            gate.activate()
        } catch {
            await stopLiveInputs()
            throw error
        }
    }

    private func updateInterruptionBanner() {
        switch (callChannel.interruptionMessage, micChannel.interruptionMessage) {
        case (.some, .some):
            interruptionBanner = "System audio and your microphone stopped sending audio. Meeting Pony is reconnecting, and the recording continues."
        case (let message?, nil), (nil, let message?):
            interruptionBanner = message
        case (nil, nil):
            interruptionBanner = nil
        }
    }

    /// Says when an input stops delivering audio mid-recording, and clears it when audio returns.
    private func captureChanged(_ event: CaptureEvent, on channel: AudioChannel, gate: LiveInputGate) {
        guard activeGate === gate, channel.isCapturing else { return }
        switch event {
        case .interrupted:
            let message = channel.kind == .call
                ? "System audio stopped arriving. Meeting Pony is reconnecting to it, and the recording continues."
                : "Your microphone stopped sending audio. The recording continues, and your microphone is picked up again as soon as it’s available."
            channel.interruptionMessage = message
            updateInterruptionBanner()
        case .resumed:
            channel.interruptionMessage = nil
            updateInterruptionBanner()
        case .switchedDevice:
            PerfLog.shared.log("MIC_SWITCHED_DEVICE")
        }
    }

    /// Test helper: activates both live input channels under a fresh gate and returns event dispatchers.
    func simulateLiveChannelsForTesting() -> (callEvent: @MainActor (CaptureEvent) -> Void, micEvent: @MainActor (CaptureEvent) -> Void) {
        let gate = LiveInputGate()
        activeGate = gate
        callChannel.isCapturing = true
        micChannel.isCapturing = true
        gate.activate()
        return (
            callEvent: { [weak self] event in
                guard let self else { return }
                self.captureChanged(event, on: self.callChannel, gate: gate)
            },
            micEvent: { [weak self] event in
                guard let self else { return }
                self.captureChanged(event, on: self.micChannel, gate: gate)
            }
        )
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
            sourceName: MeetingRecord.demoSourceName,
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
        panel.allowedContentTypes = [.audio, .wav, .mp3, .mpeg4Audio, .aiff, .mpeg4Movie, .quickTimeMovie]

        if panel.runModal() == .OK, let url = panel.url {
            importAudioFile(at: url)
        }
    }

    /// Files dropped on the window. Imports run one at a time, so several files are refused
    /// rather than transcribing one of them and silently ignoring the rest.
    func importDroppedFiles(_ urls: [URL]) {
        guard phase == .idle else { return }
        guard let url = urls.first else {
            errorBanner = "Meeting Pony couldn’t read the dropped item. Try File → Transcribe Audio File… instead."
            return
        }
        guard urls.count == 1 else {
            errorBanner = "Meeting Pony transcribes one file at a time. Drop a single audio or video file."
            return
        }
        importAudioFile(at: url)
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
        let expectedDuration: TimeInterval
        do {
            expectedDuration = try AudioFileStreamer.validateReadableFile(at: fileURL)
        } catch {
            errorBanner = error.localizedDescription
            return
        }

        phase = .starting

        startTask = Task {
            defer { startTask = nil }
            do {
                try Task.checkCancellation()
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
                    translationTargetLanguage: willTranslate ? "en" : nil,
                    expectedDurationSeconds: (mode == .liveDemo) ? nil : expectedDuration
                )
                meetings.insert(record, at: 0)
                selectedMeetingID = record.id
                activeMeetingID = record.id
                store.save(record)

                await prepareSpeakerModel()
                try Task.checkCancellation()
                beginSpeakerSession(record.id)
                meters.demoProgress = 0

                let realTime = speedMultiplier > 0
                let transcriber = try await startTranscriber(on: callChannel, localeIdentifier: sessionLocale,
                                                             liveDictation: realTime, errorPrefix: "Transcription error")
                try Task.checkCancellation()

                if mode != .liveDemo { nextMeetingVocabulary = "" }
                meters.start(wallClock: false, trackRemote: false, trackMicSilence: false)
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
                    onAudio: callChannel.sink(for: transcriber, recorder: recorder),
                    onProgress: { [weak self] elapsed, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeMeetingID == record.id, self.phase.isRecording else { return }
                            self.meters.demoProgress = total > 0 ? min(1.0, elapsed / total) : 0
                            self.meters.elapsedSeconds = elapsed
                        }
                    },
                    onFinished: {},
                    onComplete: { [weak self] result in
                        Task { @MainActor [weak self] in
                            self?.handleAudioStreamCompletion(result, meetingID: record.id, mode: mode)
                        }
                    }
                )
            } catch {
                await cleanupCaptureHardware()
                if let failedID = activeMeetingID,
                   let idx = meetings.firstIndex(where: { $0.id == failedID }),
                   meetings[idx].segments.isEmpty, meetings[idx].userNotes.isEmpty,
                   (try? store.delete(id: failedID)) != nil {
                    meetings.remove(at: idx)
                    selectedMeetingID = meetings.first?.id
                }
                await recorder?.discard()
                recorder = nil
                activeMeetingID = nil
                phase = .idle
                if !Task.isCancelled { errorBanner = error.localizedDescription }
            }
        }
    }

    func handleAudioStreamCompletion(_ result: AudioFileStreamResult, meetingID: UUID, mode: SessionMode) {
        if mode != .liveDemo, let idx = meetings.firstIndex(where: { $0.id == meetingID }) {
            if result.wasCancelled {
                meetings[idx].durationSeconds = max(meetings[idx].durationSeconds, result.durationRead)
                store.save(meetings[idx])
            } else if result.isIncomplete {
                meetings[idx].durationSeconds = max(meetings[idx].durationSeconds, result.durationRead)
                meetings[idx].expectedDurationSeconds = result.expectedDuration
                if let err = result.error {
                    let message = "Stopped at \(MeetingRecord.formatDuration(result.durationRead)) of \(MeetingRecord.formatDuration(result.expectedDuration)): \(err)"
                    meetings[idx].importFailureMessage = message
                    errorBanner = message
                } else {
                    meetings[idx].importFailureMessage = nil
                    errorBanner = "Imported \(MeetingRecord.formatDuration(result.durationRead)) of \(MeetingRecord.formatDuration(result.expectedDuration)). The rest of the file couldn’t be read."
                }
                store.save(meetings[idx])
            } else {
                meetings[idx].importFailureMessage = nil
                meetings[idx].expectedDurationSeconds = nil
                store.save(meetings[idx])
            }
        }
        if !result.wasCancelled, activeMeetingID == meetingID, phase.canStop {
            stopRecording()
        }
    }

    // MARK: - Pause, resume and stop

    func togglePause() {
        if phase.isPaused { resumeRecording() } else { pauseRecording() }
    }

    func pauseRecording() {
        guard case let .recording(mode) = phase else { return }
        resumeTask?.cancel()
        resumeTask = nil
        phase = .paused(mode)
        meters.stop()
        switch mode {
        case .liveCall:
            activeGate = nil
            callChannel.isCapturing = false
            micChannel.isCapturing = false
            callChannel.interruptionMessage = nil
            micChannel.interruptionMessage = nil
            updateInterruptionBanner()
            recordingClock.pause()
            cancelVolatileTranslations()
            liveCaptions.items = []
            let previousTeardown = pauseTeardownTask
            pauseTeardownTask = Task { @MainActor [weak self] in
                if let previousTeardown { await previousTeardown.value }
                guard let self else { return }
                await self.stopLiveInputs()
                self.callChannel.flushForPause()
                self.micChannel.flushForPause()
                self.callChannel.transcriber?.pause()
                self.micChannel.transcriber?.pause()
                self.playback.pause()
                self.releaseMicrophone(through: .infinity)
            }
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
            guard resumeTask == nil else { return }
            let system = callChannel.transcriber, mic = micChannel.transcriber
            guard system != nil || mic != nil else { return }
            let pendingTeardown = pauseTeardownTask
            resumeTask = Task { @MainActor [weak self] in
                defer { self?.resumeTask = nil }
                if let pendingTeardown { await pendingTeardown.value }
                guard !Task.isCancelled, let self, case .paused(.liveCall) = self.phase else { return }
                // Keep the analyzers and speaker clusters. Paused time is omitted.
                system?.resume()
                mic?.resume()
                do {
                    try await self.startLiveInputs(system: system, mic: mic)
                    guard !Task.isCancelled, case .paused(.liveCall) = self.phase else {
                        await self.stopLiveInputs()
                        return
                    }
                    self.errorBanner = nil
                    self.meters.resume()
                    self.phase = .recording(mode)
                } catch {
                    if !Task.isCancelled {
                        self.errorBanner = "Couldn’t resume. Recording is still paused. \(error.localizedDescription)"
                    }
                }
            }
        case .liveDemo, .audioImport:
            fileStreamer.resume()
            callChannel.isCapturing = true
            meters.resume()
            phase = .recording(mode)
        }
    }

    private func stopLiveInputs() async {
        activeGate = nil
        callChannel.isCapturing = false
        micChannel.isCapturing = false
        callChannel.interruptionMessage = nil
        micChannel.interruptionMessage = nil
        updateInterruptionBanner()
        await systemTap.stopAsync()
        await microphone.stopAsync()
    }

    func stopRecording() {
        guard phase.canStop else { return }
        phase = .finalizing
        resumeTask?.cancel()
        callChannel.interruptionMessage = nil
        micChannel.interruptionMessage = nil
        updateInterruptionBanner()
        if let meetingID = activeMeetingID,
           let idx = meetings.firstIndex(where: { $0.id == meetingID }),
           meetings[idx].durationSeconds < elapsedSeconds {
            meetings[idx].durationSeconds = elapsedSeconds
        }

        stopTask = Task {
            defer { stopTask = nil }
            cancelVolatileTranslations()
            await cleanupCaptureHardware()
            await drainPendingTranslations()
            if let id = activeMeetingID { await drainNotes(for: id) }
            liveCaptions.items = []
            let unsaved = recognition.endCapture()
            if !unsaved.isEmpty {
                errorBanner = "Not enough clear speech to remember \(ListFormatter.localizedString(byJoining: unsaved))’s voice. The name was kept for this recording."
            }

            if let meetingID = activeMeetingID,
               let idx = meetings.firstIndex(where: { $0.id == meetingID }) {
                meetings[idx].endedAt = Date()
                meetings[idx].echoSweepVersion = Self.currentEchoSweepVersion
                if meetings[idx].durationSeconds < elapsedSeconds {
                    meetings[idx].durationSeconds = elapsedSeconds
                }
                if let lastEnd = meetings[idx].segments.last?.endTime, lastEnd > meetings[idx].durationSeconds {
                    meetings[idx].durationSeconds = lastEnd
                }
                store.save(meetings[idx])
            }
            if let recorder {
                self.recorder = nil
                await recorder.close()
                compressAudio(for: recorder.meetingID)
            }

            activeMeetingID = nil
            noteCheckpoint = nil
            meters.demoProgress = nil
            phase = .idle
        }
    }

    // MARK: - Live notes

    /// Batch bursts of final results without restarting the clock on every sentence.
    /// Edits and out-of-order insertions invalidate any snapshot that saw the old text.
    private var noteTasks: [UUID: Task<Void, Never>] = [:]
    // One previous prefix for the current recording. A late translation or a
    // delayed mic result generally needs to replay only the last few sentences.
    private var noteCheckpoint: (id: UUID, prefix: MeetingNotes)?

    private func reviseNotes(for id: UUID, from index: Int) {
        guard let m = meetings.firstIndex(where: { $0.id == id }) else { return }
        invalidateSummary(for: m, from: index)
        noteTasks.removeValue(forKey: id)?.cancel()
        if (meetings[m].liveNotes?.processed ?? 0) > index {
            if let checkpoint = noteCheckpoint, checkpoint.id == id, checkpoint.prefix.processed <= index {
                meetings[m].liveNotes = checkpoint.prefix
            } else {
                meetings[m].liveNotes = nil
                if noteCheckpoint?.id == id { noteCheckpoint = nil }
            }
        }
        refreshNotes(for: id)
    }

    func refreshNotes(for id: UUID, rebuild: Bool = false, immediate: Bool = false) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        if rebuild {
            noteTasks.removeValue(forKey: id)?.cancel()
            invalidateSummary(for: index, from: 0)
            meetings[index].liveNotes = nil
            if noteCheckpoint?.id == id { noteCheckpoint = nil }
        }
        guard noteTasks[id] == nil, !meetings[index].segments.isEmpty else { return }
        if meetings[index].liveNotes?.processed == meetings[index].segments.count {
            // Saved recordings, corrections and the last lines after pause/stop
            // don't have another recording tick to wait for.
            if id != activeMeetingID || !phase.isRecording { refreshSummary(for: id) }
            return
        }
        noteTasks[id] = Task { [weak self] in
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard let snapshot = self?.meetings.first(where: { $0.id == id }) else { return }
            let start = PerfLog.now
            let worker = Task.detached(priority: .utility) {
                MeetingNotes.updating(snapshot.liveNotes, from: snapshot, english: snapshot.notesUseEnglish)
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, let m = self.meetings.firstIndex(where: { $0.id == id }) else { return }
            self.noteTasks[id] = nil
            if id == self.activeMeetingID, let prefix = snapshot.liveNotes, prefix.english == result.english {
                self.noteCheckpoint = (id, prefix)
            }
            self.meetings[m].liveNotes = result
            self.store.save(self.meetings[m])
            PerfLog.shared.log(String(format: "NOTES through=%.1fs segments=%d compute=%.0fms",
                                      result.through, result.processed, (PerfLog.now - start) * 1000))
            // More finals may have arrived during analysis.
            self.refreshNotes(for: id)
        }
    }

    func drainNotes(for id: UUID) async {
        refreshNotes(for: id, immediate: true)
        while let task = noteTasks[id] { await task.value }
    }

    // MARK: - Automatic recording summary

    var summaryRefreshInterval: Duration = .seconds(5)
    var useOnDeviceSummaryModel = true
    /// Optional override for on-device summary refinement (used by tests to simulate slow/failing models).
    var summaryRefinerOverride: (@Sendable (SummaryInput) async -> SummaryRefinementResult)? = nil
    private var summaryClock: Task<Void, Never>?
    private var summaryTasks: [UUID: (processed: Int, task: Task<Void, Never>)] = [:]
    private var pendingSummaryRefresh: Set<UUID> = []

    private func updateSummaryClock() {
        summaryClock?.cancel()
        summaryClock = nil
        guard let id = activeMeetingID else { return }
        guard phase.isRecording else {
            if phase.isPaused { refreshSummary(for: id) }
            return
        }
        // Run independently of the selected tab and of the rate of speech.
        let interval = summaryRefreshInterval
        summaryClock = Task { [weak self] in
            let clock = ContinuousClock()
            var next = clock.now
            while !Task.isCancelled {
                next += interval
                do { try await clock.sleep(until: next) } catch { return }
                guard let self, self.activeMeetingID == id, self.phase.isRecording else { return }
                self.refreshSummary(for: id)
                if next < clock.now - interval { next = clock.now }
            }
        }
    }

    private func invalidateSummary(for meetingIndex: Int, from index: Int) {
        let id = meetings[meetingIndex].id
        if let job = summaryTasks[id], job.processed > index {
            summaryTasks.removeValue(forKey: id)?.task.cancel()
            pendingSummaryRefresh.remove(id)
        }
        if (meetings[meetingIndex].topicSummary?.processed ?? 0) > index {
            meetings[meetingIndex].topicSummary = nil
        }
    }

    func refreshSummary(for id: UUID) {
        guard let snapshot = meetings.first(where: { $0.id == id }), !snapshot.segments.isEmpty else { return }
        let useModel = useOnDeviceSummaryModel
        let refiner = summaryRefinerOverride
        let modelAvailable = refiner != nil || MeetingSummarizer.unavailableReason == nil
        let wantsLocalRefinement = snapshot.topicSummary?.isLocalOnly == true
            && useModel
            && modelAvailable
            && activeMeetingID != id
        let alreadyCurrent = snapshot.topicSummary?.processed == snapshot.segments.count && !wantsLocalRefinement
        guard !alreadyCurrent else { return }

        if let existing = summaryTasks[id] {
            if existing.processed != snapshot.segments.count || wantsLocalRefinement {
                pendingSummaryRefresh.insert(id)
            }
            return
        }

        let fallbackDelay: Duration = summaryRefreshInterval > .seconds(1)
            ? summaryRefreshInterval - .seconds(1)
            : .milliseconds(250)
        let isRecordingMeeting = activeMeetingID == id && phase.isRecording
        let hasDisplayedSummary = snapshot.topicSummary.map { !$0.topics.isEmpty } ?? false
        let hasAppleSummary = hasDisplayedSummary && snapshot.topicSummary?.source == .appleIntelligence
        let task = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                let notes = MeetingNotes.updating(snapshot.liveNotes, from: snapshot, english: snapshot.notesUseEnglish)
                return SummaryInput(meeting: snapshot, notes: notes)
            }
            let input = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self else { return }

            let canRefine = useModel && input.evidence.count >= 2 && modelAvailable
            let currentlyHasAppleSummary = self.meetings.first(where: { $0.id == id })?.topicSummary.map {
                !$0.topics.isEmpty && $0.source == .appleIntelligence
            } ?? hasAppleSummary

            if !hasDisplayedSummary || (!canRefine && !(isRecordingMeeting && currentlyHasAppleSummary)) {
                self.publishSummary(input.local, for: id)
            }

            if canRefine {
                let allowFallback = hasDisplayedSummary && !(isRecordingMeeting && currentlyHasAppleSummary)
                let fallback: Task<Void, Never>? = allowFallback ? Task { [weak self] in
                    do { try await Task.sleep(for: fallbackDelay) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    let keepAI = self.activeMeetingID == id && self.phase.isRecording
                        && (self.meetings.first(where: { $0.id == id })?.topicSummary?.source == .appleIntelligence)
                    guard !keepAI else { return }
                    self.publishSummary(input.local, for: id)
                } : nil
                defer { fallback?.cancel() }

                let result: SummaryRefinementResult
                if let refiner {
                    result = await refiner(input)
                } else {
                    result = await input.refineOnDevice()
                }
                fallback?.cancel()
                guard !Task.isCancelled else { return }

                switch result {
                case .refined(let refined):
                    self.publishSummary(refined, for: id)
                case .failed(let reason):
                    PerfLog.shared.log("SUMMARY_REFINE_FAILED meeting=\(id.uuidString) reason=\(reason)")
                    let hasAnySummary = self.meetings.first(where: { $0.id == id })?.topicSummary.map { !$0.topics.isEmpty } ?? false
                    if !hasAnySummary {
                        self.publishSummary(input.local, for: id)
                    }
                case .skipped(let reason):
                    PerfLog.shared.log("SUMMARY_REFINE_SKIPPED meeting=\(id.uuidString) reason=\(reason)")
                    let hasAnySummary = self.meetings.first(where: { $0.id == id })?.topicSummary.map { !$0.topics.isEmpty } ?? false
                    if !hasAnySummary {
                        self.publishSummary(input.local, for: id)
                    }
                }
            }

            guard !Task.isCancelled else { return }
            self.summaryTasks[id] = nil
            if self.pendingSummaryRefresh.remove(id) != nil {
                self.refreshSummary(for: id)
            }
        }
        summaryTasks[id] = (snapshot.segments.count, task)
    }

    func drainSummary(for id: UUID) async {
        refreshSummary(for: id)
        while let job = summaryTasks[id] { await job.task.value }
    }

    private func publishSummary(_ summary: RecordingSummary, for id: UUID) {
        guard let index = meetings.firstIndex(where: { $0.id == id }),
              meetings[index].topicSummary != summary else { return }
        meetings[index].topicSummary = summary
        store.save(meetings[index])
    }

    // MARK: - Live & Recorded Q&A

    private var questionTask: Task<Void, Never>?
    private var questionTimeout: Task<Void, Never>?

    func cancelQuestion(message: String? = nil) {
        questionTask?.cancel()
        questionTask = nil
        questionTimeout?.cancel()
        questionTimeout = nil
        qaJob.finish(error: message)
    }

    func askQuestion(meetingID: UUID, question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !qaJob.isRunning,
              let meeting = meetings.first(where: { $0.id == meetingID }), !meeting.segments.isEmpty else { return }

        let started = Date()
        let transcriptTime = activeMeetingID == meetingID ? meeting.segments.map(\.endTime).max() : nil
        qaJob.begin(meetingID: meetingID, question: trimmed)
        questionTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            self?.cancelQuestion(message: "This question took too long. Try a shorter question or open Summary.")
        }
        questionTask = Task {
            do {
                let report = try await summarizer.answer(meeting: meeting, question: trimmed,
                                                         preferEnglishTranslation: englishOnlyTranscript)
                guard !Task.isCancelled else { return }
                if let idx = meetings.firstIndex(where: { $0.id == meetingID }) {
                    var entry = MeetingQAEntry(question: trimmed, answer: report.text, askedAt: started,
                                               transcriptTime: transcriptTime)
                    entry.citations = report.citations
                    meetings[idx].qaHistory.append(entry)
                    store.save(meetings[idx])
                }
                qaJob.finish(error: nil)
            } catch {
                guard !Task.isCancelled else { return }
                qaJob.finish(error: error.localizedDescription)
            }
            questionTimeout?.cancel()
            questionTimeout = nil
            questionTask = nil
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

    // MARK: - Questions about every meeting

    private var archiveTask: Task<Void, Never>?

    func askArchive(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !archiveQA.isRunning, !meetings.isEmpty else { return }
        archiveQA.begin(trimmed)
        let snapshot = meetings, english = englishOnlyTranscript, summarizer = summarizer
        archiveTask = Task { [weak self] in
            // Several model requests can be needed, so this gets longer than a single meeting.
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(45)) } catch { return }
                self?.cancelArchiveQuestion(message: "This question took too long. Add a name, a topic or a period such as “last week”.")
            }
            defer { timeout.cancel() }
            do {
                let answer = try await summarizer.answer(archive: snapshot, question: trimmed, preferEnglishTranslation: english)
                guard !Task.isCancelled, let self else { return }
                // A meeting deleted while the answer was being written must not reappear in it.
                self.archiveQA.finish(answer.keeping(meetings: Set(self.meetings.map(\.id))))
            } catch {
                guard !Task.isCancelled else { return }
                self?.archiveQA.fail(error.localizedDescription)
            }
        }
    }

    func cancelArchiveQuestion(message: String? = nil) {
        archiveTask?.cancel()
        archiveTask = nil
        archiveQA.fail(message)
    }

    // MARK: - Your own notes

    /// The moment a new note is about: now while recording, or the replay position afterwards.
    func noteTime(for meetingID: UUID) -> TimeInterval? {
        if activeMeetingID == meetingID { return phase.canStop ? elapsedSeconds : nil }
        return replay.meetingID == meetingID && replay.position > 0 ? replay.position : nil
    }

    func addNote(_ text: String, to meetingID: UUID, at time: TimeInterval?, undoManager: UndoManager? = nil) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let m = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        setNotes(meetings[m].userNotes + [UserNote(text: body, time: time)], in: meetingID, action: "Add Note", undoManager: undoManager)
    }

    /// Clearing a note's text deletes it.
    func updateNote(_ noteID: UUID, in meetingID: UUID, text: String, undoManager: UndoManager? = nil) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return deleteNote(noteID, in: meetingID, undoManager: undoManager) }
        guard var notes = meetings.first(where: { $0.id == meetingID })?.userNotes,
              let n = notes.firstIndex(where: { $0.id == noteID }), notes[n].text != body else { return }
        notes[n].text = body
        setNotes(notes, in: meetingID, action: "Edit Note", undoManager: undoManager)
    }

    func deleteNote(_ noteID: UUID, in meetingID: UUID, undoManager: UndoManager? = nil) {
        guard let notes = meetings.first(where: { $0.id == meetingID })?.userNotes,
              notes.contains(where: { $0.id == noteID }) else { return }
        setNotes(notes.filter { $0.id != noteID }, in: meetingID, action: "Delete Note", undoManager: undoManager)
    }

    private func setNotes(_ notes: [UserNote], in meetingID: UUID, action: String, undoManager: UndoManager?) {
        guard let m = meetings.firstIndex(where: { $0.id == meetingID }) else { return }
        let previous = meetings[m].userNotes
        meetings[m].userNotes = UserNote.ordered(notes)
        store.save(meetings[m])
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] controller in
            controller.setNotes(previous, in: meetingID, action: action, undoManager: undoManager)
        }
        undoManager?.setActionName(action)
    }

    // MARK: - Saving and replaying audio

    private func startSavingAudio(for id: UUID) {
        recorder = nil
        guard savesAudio else { return }
        do {
            recorder = try SessionAudioRecorder(meetingID: id, archive: audioArchive) { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.errorBanner = "Audio stopped saving. The transcript continues. \(error.localizedDescription)"
                }
            }
        } catch {
            errorBanner = "Audio can’t be saved for this recording. The transcript continues. \(error.localizedDescription)"
        }
    }

    private func compressAudio(for id: UUID) {
        guard preparingAudioIDs.insert(id).inserted else { return }
        let archive = audioArchive
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Result { try archive.finish(id) } }.value
            guard let self else { return }
            self.preparingAudioIDs.remove(id)
            switch result {
            case .success(let saved):
                guard saved else { return }
                self.savedAudioIDs.insert(id)
                if !self.meetings.contains(where: { $0.id == id }) { self.setAudioAside(for: id, title: "the deleted recording") }
            case .failure(let error):
                self.errorBanner = "Couldn’t finish saving the audio. Meeting Pony will try again the next time it opens. \(error.localizedDescription)"
            }
        }
    }

    /// Finds saved audio at launch, and finishes any that a quit or crash interrupted.
    private func loadSavedAudio() {
        audioArchive.emptyDeleted()
        let known = Set(meetings.map(\.id))
        savedAudioIDs = audioArchive.savedMeetingIDs.intersection(known)
        for id in audioArchive.unfinishedMeetingIDs.intersection(known) where id != activeMeetingID {
            compressAudio(for: id)
        }
    }

    /// Deleted audio waits in its own folder while Undo is offered, then goes to the Trash.
    private func setAudioAside(for id: UUID, title: String) {
        if replay.meetingID == id { replay.close() }
        if !preparingAudioIDs.contains(id) { audioArchive.removeRaw(for: id) }
        guard savedAudioIDs.remove(id) != nil else { return }
        do {
            try audioArchive.markDeleted(id)
        } catch {
            errorBanner = "Couldn’t delete the audio of “\(title)”. \(error.localizedDescription)"
            return
        }
        let archive = audioArchive
        Task {
            try? await Task.sleep(for: .seconds(8))
            archive.emptyDeleted([id])
        }
    }

    /// Moves a meeting's audio to the Trash and keeps its transcript.
    func deleteAudio(for id: UUID) {
        guard let meeting = meetings.first(where: { $0.id == id }) else { return }
        setAudioAside(for: id, title: meeting.title)
        audioArchive.emptyDeleted([id])
    }

    func revealAudioInFinder(for id: UUID) {
        guard savedAudioIDs.contains(id) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([audioArchive.url(for: id)])
    }

    /// Replay is unavailable during a recording, when the microphone would pick it up.
    func canReplay(_ id: UUID) -> Bool { savedAudioIDs.contains(id) && phase == .idle }

    /// Moves the replay position. Opening the audio doesn't start it.
    @discardableResult
    func seekReplay(_ id: UUID, to time: TimeInterval?) -> Bool {
        guard canReplay(id), let meeting = meetings.first(where: { $0.id == id }) else { return false }
        do {
            try replay.open(meeting, url: audioArchive.url(for: id))
        } catch {
            errorBanner = "Couldn’t open the audio of “\(meeting.title)”. \(error.localizedDescription)"
            return false
        }
        if let time { replay.seek(to: time) }
        return true
    }

    func playAudio(_ id: UUID, from time: TimeInterval? = nil) {
        if seekReplay(id, to: time) { replay.play() }
    }

    func toggleReplay(_ id: UUID) {
        if replay.meetingID == id, replay.isPlaying { replay.pause() } else { playAudio(id) }
    }

    // MARK: - Transcription Event Handling

    /// Both inputs keep independent speaker recognition after microphone echo filtering.
    private func handleTranscriptionEvent(_ event: LiveTranscriptionEvent, on channel: AudioChannel, acousticEcho: AcousticEchoDetector.Evidence) {
        guard event.isFinal || phase.isRecording else { return }
        let isMic = channel.kind == .microphone
        PerfLog.shared.log(String(format: "UI_APPLY %@ %@ hop=%.0fms words=%d", isMic ? "mic" : "remote", event.isFinal ? "FINAL" : "live",
                                  (PerfLog.now - event.emittedAt) * 1000, event.text.split(separator: " ").count))
        guard let meetingID = activeMeetingID,
              let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }

        if echoDetector != nil {
            if isMic {
                playback.local(event)
                if acousticEcho == .echo {
                    clearLiveCaption(on: channel, through: event.utterance)
                    if event.isFinal {
                        archiveAcousticEcho(event, on: channel, meetingID: meetingID)
                    }
                    return
                }
                let possible = acousticEcho == .possible && playback.waitingForSystem(at: event.startTime)
                if possible || playback.overlapsPlayback(event) {
                    clearLiveCaption(on: channel, through: event.utterance)
                    if !event.isFinal { return }
                    // A faster mic final may match only provisional system text.
                    // Hold it until the digital input catches up, never discard it
                    // based on the preview. Independent speech is not delayed.
                    if phase.isRecording && committedSystemTime + 0.2 < event.endTime {
                        pendingMic.append((event, acousticEcho == .possible))
                        let end = event.endTime
                        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                            guard let self, self.activeMeetingID == meetingID else { return }
                            self.releaseMicrophone(through: end)
                        }
                        return
                    }
                }
            } else {
                playback.system(event)
                if let mic = playback.microphone, playback.overlapsPlayback(mic) {
                    clearLiveCaption(on: micChannel, through: mic.utterance)
                }
            }
        }
        if event.text.isEmpty {
            clearLiveCaption(on: channel, through: event.utterance)
        } else if event.isFinal {
            attributeSpeakers(of: event, on: channel, meetingID: meetingID,
                              possibleEcho: isMic && acousticEcho == .possible)
        } else {
            showLiveCaption(event, on: channel, inMeetingAt: idx)
        }
    }

    private func archiveAcousticEcho(_ event: LiveTranscriptionEvent, on channel: AudioChannel, meetingID: UUID) {
        let trimmed = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let diarizer = channel.diarizer
        let pending = channel.pendingResults
        pending.enter()
        channel.attributionQueue.async { [weak self] in
            let pieces = diarizer.assignSpeakers(for: event)
            Task { @MainActor [weak self] in
                defer { pending.leave() }
                guard let self, self.activeMeetingID == meetingID,
                      let index = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                self.storeAcousticEchoLines(event, pieces: pieces, channel: channel, inMeetingAt: index)
                self.store.save(self.meetings[index])
            }
        }
    }

    private func storeAcousticEchoLines(
        _ event: LiveTranscriptionEvent,
        pieces: [AttributedSpeech],
        channel: AudioChannel,
        inMeetingAt index: Int
    ) {
        var meeting = meetings[index]
        var echoes = meeting.microphoneEchoes ?? MicrophoneEchoes()
        var addedAny = false
        for piece in pieces {
            let resolvedSpeaker = resolveMicSpeakerLabel(piece.speaker, meeting: meeting)
            for var line in event.sentences(in: piece) {
                line.source = channel.segmentSource
                line.text = vocabulary.correcting(line.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.text.isEmpty else { continue }
                if meeting.speaker(for: line.speakerId) == nil,
                   !echoes.speakers.contains(where: { $0.id == line.speakerId }) {
                    var speaker = resolvedSpeaker
                    speaker.segmentCount = 0
                    speaker.totalSpeakingSeconds = 0
                    echoes.speakers.append(speaker)
                }
                echoes.lines.append(line)
                addedAny = true
            }
        }
        guard addedAny else { return }
        meeting.microphoneEchoes = echoes
        meetings[index] = meeting
    }

    /// Test helper: injects a microphone transcription event with explicit acoustic echo evidence and awaits completion.
    func injectMicrophoneTranscriptionEventForTesting(
        _ event: LiveTranscriptionEvent,
        acousticEcho: AcousticEchoDetector.Evidence,
        enableEchoDetector: Bool = true
    ) async {
        if enableEchoDetector && echoDetector == nil {
            echoDetector = AcousticEchoDetector()
        }
        handleTranscriptionEvent(event, on: micChannel, acousticEcho: acousticEcho)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            micChannel.pendingResults.notify(queue: micChannel.attributionQueue) { cont.resume() }
        }
    }

    private func releaseMicrophone(through time: Double) {
        guard !pendingMic.isEmpty, let id = activeMeetingID else { return }
        let ready = pendingMic.filter { $0.event.endTime <= time }
        pendingMic.removeAll { $0.event.endTime <= time }
        for item in ready {
            attributeSpeakers(of: item.event, on: micChannel, meetingID: id, possibleEcho: item.possibleEcho)
        }
    }

    /// Splits a finished sentence between speakers on the channel's queue, then records the pieces.
    private func attributeSpeakers(of event: LiveTranscriptionEvent, on channel: AudioChannel, meetingID: UUID,
                                   possibleEcho: Bool = false) {
        let diarizer = channel.diarizer
        let pending = channel.pendingResults
        let isMic = channel.kind == .microphone
        pending.enter()
        channel.attributionQueue.async { [weak self] in
            let pieces = diarizer.assignSpeakers(for: event)
            let samples = isMic ? [:] : diarizer.profileSamples(for: pieces)
            Task { @MainActor [weak self] in
                defer { pending.leave() }
                guard let self, self.activeMeetingID == meetingID,
                      let index = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                let retained = self.commit(event, pieces: pieces, channel: channel, inMeetingAt: index,
                                           possibleEcho: possibleEcho)
                self.clearLiveCaption(on: channel, through: event.utterance)
                if isMic {
                    // Never enroll the loudspeaker as a second copy of someone's voice.
                    self.observeRoomSpeakers(retained, meetingID: meetingID)
                } else {
                    self.recognize(samples, inMeetingAt: index)
                    self.committedSystemTime = max(self.committedSystemTime, event.endTime)
                    self.releaseMicrophone(through: self.committedSystemTime + 0.2)
                }
                self.store.save(self.meetings[index])
            }
        }
    }

    private func observeRoomSpeakers(_ lines: [TranscriptSegment], meetingID: UUID) {
        guard let meeting = meetings.first(where: { $0.id == meetingID }) else { return }
        let pieces = lines.compactMap { line -> AttributedSpeech? in
            guard let speaker = meeting.speaker(for: line.speakerId) else { return nil }
            return AttributedSpeech(speaker: speaker, text: line.text, startTime: line.startTime, endTime: line.endTime)
        }
        guard !pieces.isEmpty else { return }
        let pending = micChannel.pendingResults, diarizer = micChannel.diarizer
        pending.enter()
        micChannel.attributionQueue.async { [weak self] in
            let samples = diarizer.profileSamples(for: pieces)
            Task { @MainActor [weak self] in
                defer { pending.leave() }
                guard let self, self.activeMeetingID == meetingID,
                      let index = self.meetings.firstIndex(where: { $0.id == meetingID }) else { return }
                self.recognize(samples, inMeetingAt: index)
            }
        }
    }

    private func clearLiveCaption(on channel: AudioChannel, through utterance: Int) {
        if liveCaptions.remove(id: channel.captionID, through: utterance) { cancelVolatileTranslation(id: channel.captionID) }
    }

    /// Publish words before waiting for speaker activity. Each sentence starts in its own
    /// provisional row until its own audio identifies a speaker, so a new person's first
    /// words never land in the previous speaker's line, even on the same channel.
    private func showLiveCaption(_ event: LiveTranscriptionEvent, on channel: AudioChannel,
                                 inMeetingAt idx: Int) {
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
            id: id, speakerId: UUID(),
            speakerLabel: mic ? "Microphone" : "Speaker",
            colorHex: VolatileCaption.provisionalColorHex,
            text: event.text, startTime: event.startTime, source: channel.segmentSource, translatesToEnglish: translate,
            utterance: event.utterance, isProvisional: true
        )
        caption.text = event.text
        caption.startTime = min(caption.startTime, event.startTime)
        if let speaker = meetings[idx].speaker(for: caption.speakerId) { caption.speakerLabel = speaker.label }
        liveCaptions.upsert(caption)
        if translate {
            scheduleVolatileTranslation(captionID: id, text: event.text, localeIdentifier: channel.localeIdentifier,
                                        hasExistingTranslation: caption.translatedText != nil)
        }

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
                // A system speaker can be named before the first sentence ends.
                // Wait for confirmation on the mic, which may be hearing playback.
                if !mic && self.meetings[index].speaker(for: speaker.id) == nil {
                    self.meetings[index].speakers.append(speaker)
                }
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

    /// Use distinct mic labels from the first word of a call, even if the mic speaks first.
    func resolveMicSpeakerLabel(
        _ speaker: SpeakerProfile,
        meeting: MeetingRecord
    ) -> SpeakerProfile {
        if speaker.isUnidentified == true { return speaker }
        if let existing = meeting.speaker(for: speaker.id) ?? meeting.microphoneEchoes?.speakers.first(where: { $0.id == speaker.id }) {
            var copy = speaker
            copy.profileLink = existing.profileLink
            copy.label = existing.label
            copy.colorHex = existing.colorHex
            copy.isLocalUser = existing.isLocalUser
            return copy
        }
        var copy = speaker
        let existingLabels = Set(meeting.speakers.map(\.label) + (meeting.microphoneEchoes?.speakers.map(\.label) ?? []))
        if !existingLabels.contains("Room Speaker 1") {
            copy.label = "Room Speaker 1"
            copy.colorHex = SpeakerProfile.localUserColorHex
            copy.isLocalUser = false
        } else {
            var n = 2
            while existingLabels.contains("Room Speaker \(n)") { n += 1 }
            copy.label = "Room Speaker \(n)"
        }
        return copy
    }

    /// Publish the whole recognition window once. Reconcile both arrival orders
    /// before starting translation, review, voice enrollment or notes for the lines.
    private func commit(_ event: LiveTranscriptionEvent, pieces: [AttributedSpeech], channel: AudioChannel,
                        inMeetingAt index: Int, possibleEcho: Bool = false) -> [TranscriptSegment] {
        var meeting = meetings[index]
        let oldCount = meeting.segments.count
        var firstChange = oldCount
        var added: [TranscriptSegment] = []
        for piece in pieces {
            for var line in event.sentences(in: piece) {
                line.source = channel.segmentSource
                line.text = vocabulary.correcting(line.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.text.isEmpty else { continue }
                if meeting.speaker(for: line.speakerId) == nil {
                    var speaker = channel.kind == .microphone
                        ? resolveMicSpeakerLabel(piece.speaker, meeting: meeting) : piece.speaker
                    speaker.segmentCount = 0
                    speaker.totalSpeakingSeconds = 0
                    meeting.speakers.append(speaker)
                }
                if let s = meeting.speakers.firstIndex(where: { $0.id == line.speakerId }) {
                    meeting.speakers[s].segmentCount += 1
                    meeting.speakers[s].totalSpeakingSeconds += line.duration
                }
                let insertion = meeting.segments.lastIndex { $0.startTime <= line.startTime }.map { $0 + 1 } ?? 0
                firstChange = min(firstChange, insertion)
                meeting.segments.insert(line, at: insertion)
                meeting.durationSeconds = max(meeting.durationSeconds, line.endTime)
                added.append(line)
            }
        }
        if possibleEcho {
            possibleAcousticEchoes.formUnion(added.map(\.id))
        }
        if echoDetector != nil,
           let changed = meeting.hidePlaybackEchoes(near: event.startTime...max(event.endTime, event.startTime),
                                                    acousticMatches: possibleAcousticEchoes) {
            firstChange = min(firstChange, changed)
            let remaining = Set(meeting.segments.map(\.id))
            added.removeAll { !remaining.contains($0.id) }
            possibleAcousticEchoes.formIntersection(remaining)
        }
        meetings[index] = meeting
        if firstChange < oldCount {
            reviseNotes(for: meeting.id, from: firstChange)
        } else {
            refreshNotes(for: meeting.id)
        }
        for line in added {
            if channel.translatesToEnglish {
                enqueueSegmentTranslation(meetingID: meeting.id, segmentID: line.id, pieceText: line.text,
                                          localeIdentifier: channel.localeIdentifier)
            }
            if line.needsReview { enqueueReview(line, channel: channel, meetingID: meeting.id) }
        }
        return added
    }

    private func enqueueReview(_ line: TranscriptSegment, channel: AudioChannel, meetingID: UUID) {
        // Keep a bounded queue on fast imports. Even unreviewed lines retain their uncertainty badge.
        guard pendingReviews < 8, line.duration >= 0.4 else { return }
        let samples = channel.diarizer.reviewSamples(from: line.startTime, to: line.endTime)
        guard !samples.isEmpty else { return }
        let locale = channel.localeIdentifier, vocab = vocabulary, previous = reviewTail
        pendingReviews += 1
        reviewTail = Task { [weak self] in
            if let previous { await previous.value }
            defer {
                self?.pendingReviews -= 1
                if self?.pendingReviews == 0 { self?.reviewTail = nil }
            }
            guard !Task.isCancelled,
                  let result = try? await RecognitionReview.dictation(samples, localeID: locale, hints: vocab.hints),
                  let self, let m = self.meetings.firstIndex(where: { $0.id == meetingID }),
                  let s = self.meetings[m].segments.firstIndex(where: { $0.id == line.id }),
                  self.meetings[m].segments[s].text == line.text,
                  self.meetings[m].segments[s].reviewed != true else { return }
            let alternative = vocab.correcting(result).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alternative.isEmpty, alternative.localizedCaseInsensitiveCompare(line.text) != .orderedSame else { return }
            self.meetings[m].segments[s].alternativeText = alternative
            self.store.save(self.meetings[m])
        }
    }

    func acceptTranscript(meetingID: UUID, segmentID: UUID) {
        guard let m = meetings.firstIndex(where: { $0.id == meetingID }),
              let s = meetings[m].segments.firstIndex(where: { $0.id == segmentID }) else { return }
        guard meetings[m].segments[s].needsReview else { return }
        meetings[m].editedAt = Date()
        meetings[m].segments[s].reviewed = true
        meetings[m].segments[s].alternativeText = nil
        reviseNotes(for: meetingID, from: s)
        store.save(meetings[m])
    }

    // MARK: - Live Translation Pipeline

    private func enqueueSegmentTranslation(
        meetingID: UUID,
        segmentID: UUID,
        pieceText: String,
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

                self.meetings[mIdx].segments[sIdx].translatedText = translated
                self.meetings[mIdx].translationTargetLanguage = "en"
                self.reviseNotes(for: meetingID, from: sIdx)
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

    /// While recording, a speaker can be named before enough clear speech has been heard.
    func canRememberLater(meetingID: UUID, speakerID: UUID) -> Bool {
        activeMeetingID == meetingID && recognition.meetingID == meetingID
            && meetings.first(where: { $0.id == meetingID })?.speaker(for: speakerID)?.isUnidentified != true
            && NeuralSpeakerEmbedder.shared.isReady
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
        guard speaker.isUnidentified != true else { return }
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
        guard meetings[m].speakers[s].isUnidentified != true else { return }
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
            func update(_ speakers: inout [SpeakerProfile]) {
                for s in speakers.indices where speakers[s].profileLink?.profileID == id {
                    let nameOnly = speakers[s].profileLink == .nameOnly(id)
                    speakers[s].profileLink = target.map { nameOnly ? .nameOnly($0) : .linked($0) } ?? .unlinked
                    changed = true
                }
            }
            update(&meeting.speakers)
            if var echoes = meeting.microphoneEchoes {
                update(&echoes.speakers)
                meeting.microphoneEchoes = echoes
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

        guard meetings[mIdx].speakers[sIdx].isUnidentified != true else { return }
        if meetings[mIdx].speakers[sIdx].label != cleaned {
            meetings[mIdx].speakers[sIdx].label = cleaned
            meetings[mIdx].editedAt = Date()
            refreshNotes(for: meetingID, rebuild: true)
        }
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
            reviseNotes(for: meetingID, from: s)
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
        let previousReviewed = meetings[m].segments[s].reviewed
        let secondPass = meetings[m].segments[s].alternativeText
        let previousTranslatedText = meetings[m].segments[s].translatedText
        let hadTranslation = meetings[m].segments[s].hasTranslation
        meetings[m].segments[s].text = corrected
        // Always mark any edited original line as reviewed so playback-echo filtering
        // never hides a user-corrected microphone line on relaunch.
        meetings[m].segments[s].reviewed = true
        meetings[m].segments[s].alternativeText = nil
        // The translation described the old wording. Drop it until the corrected line is
        // translated, so a failed or late translation can't put the old words back.
        translationRevisions[segmentID, default: 0] += 1
        meetings[m].segments[s].translatedText = nil
        meetings[m].editedAt = Date()
        reviseNotes(for: meetingID, from: s)
        store.save(meetings[m])

        if meetings[m].translationTargetLanguage != nil || hadTranslation,
           let localeID = meetings[m].sourceLocale(for: meetings[m].segments[s]),
           !SupportedSpeechLanguage.isEnglishLocale(localeID) {
            enqueueSegmentTranslation(
                meetingID: meetingID,
                segmentID: segmentID,
                pieceText: corrected,
                localeIdentifier: localeID
            )
        }

        undoManager?.registerUndo(withTarget: self) { [weak undoManager] controller in
            controller.correctTranscript(meetingID: meetingID, segmentID: segmentID,
                                         replacing: corrected, with: previous,
                                         editingTranslation: false, undoManager: undoManager)
            if let m = controller.meetings.firstIndex(where: { $0.id == meetingID }),
               let s = controller.meetings[m].segments.firstIndex(where: { $0.id == segmentID }),
               controller.meetings[m].segments[s].text.hasPrefix(previous) {
                controller.meetings[m].segments[s].reviewed = previousReviewed
                controller.meetings[m].segments[s].alternativeText = secondPass
                controller.translationRevisions[segmentID, default: 0] += 1
                controller.meetings[m].segments[s].translatedText = previousTranslatedText
                controller.reviseNotes(for: meetingID, from: s)
                controller.store.save(controller.meetings[m])
            }
        }
        undoManager?.setActionName("Edit Transcript")
    }

    /// Assign only this sentence when there was no usable voice sample. Never
    /// rename all unrelated unidentified fragments or create a saved voiceprint.
    func assignUnidentifiedLine(meetingID: UUID, segmentID: UUID, name: String) {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, let m = meetings.firstIndex(where: { $0.id == meetingID }),
              let segment = meetings[m].segments.first(where: { $0.id == segmentID }),
              meetings[m].speaker(for: segment.speakerId)?.isUnidentified == true else { return }
        let matches = meetings[m].speakers.filter { $0.isUnidentified != true && $0.label.localizedCaseInsensitiveCompare(label) == .orderedSame }
        guard matches.count <= 1 else {
            errorBanner = "More than one speaker has this name. Choose a speaker from the sentence menu."
            return
        }
        let color = SpeakerProfile.palette[meetings[m].speakers.count % SpeakerProfile.palette.count]
        let target = matches.first ?? SpeakerProfile(label: label, colorHex: color)
        if matches.isEmpty { meetings[m].speakers.append(target) }
        reassignSegment(meetingID: meetingID, segmentID: segmentID, newSpeakerID: target.id)
    }

    func reassignSegment(meetingID: UUID, segmentID: UUID, newSpeakerID: UUID) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
              let segIdx = meetings[mIdx].segments.firstIndex(where: { $0.id == segmentID }) else { return }

        guard meetings[mIdx].speaker(for: newSpeakerID) != nil, meetings[mIdx].segments[segIdx].speakerId != newSpeakerID else { return }
        meetings[mIdx].segments[segIdx].speakerId = newSpeakerID
        recomputeSpeakerStats(inMeetingAt: mIdx)
        meetings[mIdx].speakers.removeAll { $0.isUnidentified == true && $0.segmentCount == 0 }
        meetings[mIdx].editedAt = Date()
        reviseNotes(for: meetingID, from: segIdx)
        store.save(meetings[mIdx])
    }

    func toggleMicrophoneEchoes(meetingID: UUID) {
        guard meetingID != activeMeetingID,
              let index = meetings.firstIndex(where: { $0.id == meetingID }),
              let echoes = meetings[index].microphoneEchoes else { return }
        if echoes.restored {
            meetings[index].microphoneEchoes = nil
            meetings[index].hidePlaybackEchoes()
        } else {
            meetings[index].restorePlaybackEchoes()
        }
        recomputeSpeakerStats(inMeetingAt: index)
        meetings[index].editedAt = Date()
        refreshNotes(for: meetingID, rebuild: true)
        store.save(meetings[index])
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
        if let resuming = resumeTask {
            resuming.cancel()
            await resuming.value
            resumeTask = nil
        }
        if let teardown = pauseTeardownTask {
            await teardown.value
            pauseTeardownTask = nil
        }
        await stopLiveInputs()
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
        // A transcriber can emit its last sentence inside stopAndFinalize.
        // Wait until that sentence and its speaker have both reached the meeting.
        for channel in channels {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                channel.pendingResults.notify(queue: channel.attributionQueue) { cont.resume() }
            }
            if channel.kind == .call { releaseMicrophone(through: .infinity) }
        }
        playback = LivePlayback()
        possibleAcousticEchoes.removeAll()
        for channel in channels { channel.diarizer.discardAudio() }
        echoDetector = nil
    }

}
