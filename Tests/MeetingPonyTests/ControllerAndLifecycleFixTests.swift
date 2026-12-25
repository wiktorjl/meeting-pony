import AVFoundation
import Foundation
import Testing
@testable import MeetingPony

@MainActor
struct ControllerAndLifecycleFixTests {
    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func setMode(_ mode: Int, of folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
    }

    private final class StubTranslator: LiveTextTranslating, @unchecked Sendable {
        private let lock = NSLock()
        private var recordedCalls: [(text: String, locale: String)] = []
        let transform: @Sendable (String, String) async throws -> String

        init(transform: @escaping @Sendable (String, String) async throws -> String) {
            self.transform = transform
        }

        var calls: [(text: String, locale: String)] {
            lock.withLock { recordedCalls }
        }

        func availability(for localeIdentifier: String) async -> (sourceIdentifier: String?, state: TranslationAvailabilityState) {
            if SupportedSpeechLanguage.isEnglishLocale(localeIdentifier) {
                return (nil, .alreadyEnglish)
            }
            return (Locale(identifier: localeIdentifier).language.minimalIdentifier, .installed)
        }

        func translate(_ text: String, fromLocale localeIdentifier: String) async throws -> String {
            lock.withLock { recordedCalls.append((text, localeIdentifier)) }
            return try await transform(text, localeIdentifier)
        }
    }

    private final class NoOpCapture: SystemAudioTapping, MicrophoneCapturing, @unchecked Sendable {
        func requestPermission() async -> Bool { true }
        func start(onAudio: @escaping @Sendable (CapturedAudio) -> Void,
                   onEvent: @escaping @Sendable (CaptureEvent) -> Void) throws {}
        func stop() {}
    }

    // MARK: - 1. Separate Interruption Banner (Both Recovery Orders, Error Isolation, Stop Clears)

    @Test func interruptionBannerHandlesBothRecoveryOrdersIsolatesErrorsAndClearsOnStop() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let controller = MeetingController(
            store: MeetingStore(directoryURL: dir),
            systemTap: NoOpCapture(),
            microphone: NoOpCapture()
        )
        let meeting = MeetingRecord(title: "Live Call")
        controller.meetings = [meeting]
        controller.activeMeetingID = meeting.id
        controller.phase = .recording(.liveCall)

        let events = controller.simulateLiveChannelsForTesting()

        // Existing errorBanner must not be overwritten or cleared by interruption events.
        controller.errorBanner = "Unrelated export warning"

        // Order 1: mic drops + call drops -> mic recovers -> call warning still shown -> call recovers -> cleared.
        events.micEvent(.interrupted)
        #expect(controller.interruptionBanner?.contains("microphone stopped") == true)
        #expect(controller.errorBanner == "Unrelated export warning")

        events.callEvent(.interrupted)
        #expect(controller.interruptionBanner?.contains("System audio and your microphone stopped") == true)
        #expect(controller.errorBanner == "Unrelated export warning")

        events.micEvent(.resumed)
        #expect(controller.interruptionBanner?.contains("System audio stopped") == true)
        #expect(controller.errorBanner == "Unrelated export warning")

        events.callEvent(.resumed)
        #expect(controller.interruptionBanner == nil)
        #expect(controller.errorBanner == "Unrelated export warning")

        // Order 2: mic drops + call drops -> call recovers -> mic warning STILL stays visible -> mic recovers -> cleared.
        events.micEvent(.interrupted)
        events.callEvent(.interrupted)
        #expect(controller.interruptionBanner?.contains("System audio and your microphone stopped") == true)

        events.callEvent(.resumed)
        #expect(controller.interruptionBanner?.contains("microphone stopped") == true)

        events.micEvent(.resumed)
        #expect(controller.interruptionBanner == nil)

        // Setting or clearing errorBanner does not clear interruptionBanner.
        events.micEvent(.interrupted)
        #expect(controller.interruptionBanner?.contains("microphone stopped") == true)
        controller.errorBanner = nil
        #expect(controller.interruptionBanner?.contains("microphone stopped") == true)

        // Stop during an interruption clears interruptionBanner immediately and stays clear.
        controller.stopRecording()
        #expect(controller.interruptionBanner == nil)
        let deadline = Date().addingTimeInterval(5)
        while controller.phase != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(controller.phase == .idle)
        #expect(controller.interruptionBanner == nil)
    }

    // MARK: - 2. Graceful Quit (finishAndFlushForQuit & Save Error Banner Persistence)

    @Test func finishAndFlushForQuitFinalizesActiveSessionAndFlushesSaves() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir)
        let controller = MeetingController(
            store: store,
            systemTap: NoOpCapture(),
            microphone: NoOpCapture()
        )
        let speaker = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
        let segment = TranscriptSegment(speakerId: speaker.id, text: "We agreed to ship on Friday.", startTime: 0, endTime: 3)
        let meeting = MeetingRecord(title: "Quit Mid Recording", speakers: [speaker], segments: [segment])
        controller.meetings = [meeting]
        controller.selectedMeetingID = meeting.id
        controller.activeMeetingID = meeting.id
        controller.phase = .recording(.liveCall)

        let errors = await controller.finishAndFlushForQuit(timeout: .seconds(5))
        #expect(errors.isEmpty)
        #expect(controller.phase == .idle)
        #expect(controller.activeMeetingID == nil)

        let persisted = try #require(store.loadAll().first { $0.id == meeting.id })
        #expect(persisted.endedAt != nil)
        #expect(persisted.echoSweepVersion == MeetingController.currentEchoSweepVersion)
        #expect(persisted.segments.count == 1)
    }

    @Test func saveErrorBannerIsIndependentOfErrorBannerAndClearsOnRecovery() async throws {
        let dir = temporaryDirectory()
        let store = MeetingStore(directoryURL: dir, retryBaseDelay: 0.05, retryMaxDelay: 0.1)
        defer {
            try? setMode(0o700, of: dir)
            try? FileManager.default.removeItem(at: dir)
        }

        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture())
        let meeting = MeetingRecord(title: "Unwritable Sync", endedAt: Date())
        controller.meetings = [meeting]

        try setMode(0o500, of: dir)
        store.save(meeting)
        let errors = controller.flushPendingSavesForQuit()
        #expect(!errors.isEmpty)
        #expect(controller.hasPendingFailedSaves)

        let failDeadline = Date().addingTimeInterval(3)
        while controller.saveErrorBanner == nil && Date() < failDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.saveErrorBanner?.contains("Unwritable Sync") == true)

        // Clearing errorBanner must never hide saveErrorBanner.
        controller.errorBanner = nil
        #expect(controller.saveErrorBanner?.contains("Unwritable Sync") == true)

        // Restoring write permissions lets backoff retry succeed and clears saveErrorBanner.
        try setMode(0o700, of: dir)
        let recoverDeadline = Date().addingTimeInterval(3)
        while (controller.saveErrorBanner != nil || controller.hasPendingFailedSaves) && Date() < recoverDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(controller.saveErrorBanner == nil)
        #expect(!controller.hasPendingFailedSaves)
    }

    // MARK: - 3. Failed Import Validation & Partial/Cut-Off Import Metadata

    @Test func invalidAndEmptyImportsCreateNoMeetingAndPreserveVocabulary() throws {
        let dir = temporaryDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir.appendingPathComponent("store", isDirectory: true))
        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture())
        controller.nextMeetingVocabulary = "Parakeet, WeSpeaker, AcmeCorp"

        // Case 1: plain text file disguised with a .wav extension.
        let fakeWav = dir.appendingPathComponent("notes.wav")
        try Data("this is not audio".utf8).write(to: fakeWav)

        controller.importAudioFile(at: fakeWav)
        #expect(controller.phase == .idle)
        #expect(controller.meetings.isEmpty)
        #expect(controller.activeMeetingID == nil)
        #expect(controller.nextMeetingVocabulary == "Parakeet, WeSpeaker, AcmeCorp")
        #expect(controller.errorBanner?.contains("notes.wav") == true)
        #expect(controller.errorBanner?.contains("OSStatus") != true)

        // Case 2: 0-byte audio file.
        let emptyWav = dir.appendingPathComponent("empty.wav")
        try Data().write(to: emptyWav)
        controller.errorBanner = nil

        controller.importAudioFile(at: emptyWav)
        #expect(controller.phase == .idle)
        #expect(controller.meetings.isEmpty)
        #expect(controller.nextMeetingVocabulary == "Parakeet, WeSpeaker, AcmeCorp")
        #expect(controller.errorBanner?.contains("contains no audio") == true)
        store.flushNow()
        #expect(store.loadAll().isEmpty)
    }

    @Test func droppedFilesImportOneAtATimeAndOnlyWhenIdle() throws {
        let dir = temporaryDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let controller = MeetingController(store: MeetingStore(directoryURL: dir.appendingPathComponent("store")),
                                           systemTap: NoOpCapture(), microphone: NoOpCapture())
        let notes = dir.appendingPathComponent("notes.txt")
        try Data("this is not audio".utf8).write(to: notes)

        controller.importDroppedFiles([notes, notes])
        #expect(controller.errorBanner?.contains("one file at a time") == true)
        controller.importDroppedFiles([])
        #expect(controller.errorBanner?.contains("couldn’t read the dropped item") == true)
        // A single file goes through the normal import, including its checks. Folders are refused too.
        controller.importDroppedFiles([notes])
        #expect(controller.errorBanner?.contains("notes.txt") == true)
        controller.importDroppedFiles([dir])
        #expect(controller.errorBanner?.contains(dir.lastPathComponent) == true)
        #expect(controller.phase == .idle)

        // A drop during a recording leaves the recording and its banner alone.
        controller.errorBanner = nil
        controller.phase = .recording(.liveCall)
        controller.importDroppedFiles([notes])
        #expect(controller.phase == .recording(.liveCall))
        #expect(controller.errorBanner == nil)
        controller.phase = .idle
        #expect(controller.meetings.isEmpty)
    }

    @Test func incompleteImportResultRecordsPartialMetadataAndErrorBanner() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir)
        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture())
        let meeting = MeetingRecord(
            title: "truncated_call",
            durationSeconds: 30,
            sourceName: "Imported: truncated_call.m4a",
            expectedDurationSeconds: 120
        )
        controller.meetings = [meeting]
        controller.selectedMeetingID = meeting.id
        controller.activeMeetingID = meeting.id
        controller.phase = .recording(.audioImport(fileName: "truncated_call.m4a"))

        let result = AudioFileStreamResult(
            framesRead: 480_000,
            expectedFrames: 1_920_000,
            durationRead: 30,
            expectedDuration: 120,
            error: "Stopped reading “truncated_call.m4a” because the audio file is damaged or truncated.",
            wasCancelled: false
        )
        controller.handleAudioStreamCompletion(result, meetingID: meeting.id, mode: .audioImport(fileName: "truncated_call.m4a"))

        let deadline = Date().addingTimeInterval(5)
        while controller.phase != .idle && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        let updated = try #require(controller.meetings.first { $0.id == meeting.id })
        #expect(updated.isPartialImport)
        #expect(updated.expectedDurationSeconds == 120)
        #expect(updated.importFailureMessage?.contains("00:30") == true)
        #expect(updated.importFailureMessage?.contains("02:00") == true)
        #expect(updated.partialImportStatusText == "Stopped at 00:30 of 02:00")
        #expect(controller.errorBanner == updated.importFailureMessage)
    }

    // MARK: - 4. Corrected Mic Line Survives Echo Sweep & Undo Restores Reviewed + Hand-Edited Translation

    @Test func correctedUnflaggedMicLineSurvivesEchoSweepAndUndoRestoresReviewedAndTranslation() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let translator = StubTranslator { text, locale in
            "MT[\(locale):\(text)]"
        }
        let store = MeetingStore(directoryURL: dir)
        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture(), translator: translator)

        let remoteSpeaker = SpeakerProfile(label: "Speaker 1", colorHex: SpeakerProfile.palette[0])
        let micSpeaker = SpeakerProfile(label: "Room Speaker 1", colorHex: SpeakerProfile.localUserColorHex)
        let remoteLine = TranscriptSegment(
            speakerId: remoteSpeaker.id,
            text: "Please finalize the budget report before Friday afternoon.",
            startTime: 10,
            endTime: 14,
            source: .remoteCall
        )
        // High-confidence (unflagged, needsReview == false) mic line that matches remote playback wording.
        let micLine = TranscriptSegment(
            speakerId: micSpeaker.id,
            text: "Please finalize the budget report before Friday afternoon.",
            translatedText: "Hand-edited translation",
            startTime: 10.05,
            endTime: 14.05,
            source: .localMicrophone,
            confidence: 0.96
        )
        #expect(!micLine.needsReview)
        #expect(micLine.reviewed == nil)

        let meeting = MeetingRecord(
            title: "Echo Persistence",
            speakers: [remoteSpeaker, micSpeaker],
            segments: [remoteLine, micLine],
            languageIdentifier: "pl_PL",
            translationTargetLanguage: "en"
        )
        controller.meetings = [meeting]

        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        controller.correctTranscript(
            meetingID: meeting.id,
            segmentID: micLine.id,
            replacing: micLine.text,
            with: "Please finalize the budget report before Friday afternoon!",
            undoManager: undo
        )
        undo.endUndoGrouping()
        await controller.drainPendingTranslations()

        // Any edit to an original line must set reviewed = true even when needsReview was false.
        let editedSeg = try #require(controller.meetings[0].segments.first { $0.id == micLine.id })
        #expect(editedSeg.reviewed == true)
        #expect(editedSeg.translatedText == "MT[pl_PL:Please finalize the budget report before Friday afternoon!]")

        // Verify the corrected mic line survives hidePlaybackEchoes() on relaunch.
        var relaunched = controller.meetings[0]
        relaunched.echoSweepVersion = nil
        #expect(relaunched.hidePlaybackEchoes() == nil)
        #expect(relaunched.segments.contains { $0.id == micLine.id })

        // Undo must restore prior reviewed (nil) AND the prior hand-edited translation without MT clobbering it.
        undo.undo()
        await controller.drainPendingTranslations()
        let undoneSeg = try #require(controller.meetings[0].segments.first { $0.id == micLine.id })
        #expect(undoneSeg.text == micLine.text)
        #expect(undoneSeg.reviewed == nil)
        #expect(undoneSeg.translatedText == "Hand-edited translation")
    }

    // MARK: - 5. Bilingual English Mic Line Not Translated as Call Language

    @Test func bilingualEnglishMicLineIsNotSentToTranslatorAsCallLanguage() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let translator = StubTranslator { text, locale in
            "EN[\(locale):\(text)]"
        }
        let store = MeetingStore(directoryURL: dir)
        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture(), translator: translator)

        let remoteSpeaker = SpeakerProfile(label: "Minji", colorHex: SpeakerProfile.palette[0])
        let localSpeaker = SpeakerProfile(label: "Room Speaker 1", colorHex: SpeakerProfile.localUserColorHex)
        let remoteSeg = TranscriptSegment(
            speakerId: remoteSpeaker.id,
            text: "안녕하세요, 일정을 확인해 주세요.",
            startTime: 1,
            endTime: 4,
            source: .remoteCall
        )
        let micSeg = TranscriptSegment(
            speakerId: localSpeaker.id,
            text: "Sounds good, I will send it today.",
            startTime: 5,
            endTime: 8,
            source: .localMicrophone
        )
        let meeting = MeetingRecord(
            title: "Korean Call + English Mic",
            speakers: [remoteSpeaker, localSpeaker],
            segments: [remoteSeg, micSeg],
            languageIdentifier: "ko_KR",
            translationTargetLanguage: "en",
            microphoneLanguageIdentifier: "en_US"
        )
        controller.meetings = [meeting]

        // Editing the English mic line must NOT send it to the Korean translator.
        controller.correctTranscript(
            meetingID: meeting.id,
            segmentID: micSeg.id,
            replacing: micSeg.text,
            with: "Sounds great, I will send it this afternoon."
        )
        await controller.drainPendingTranslations()
        #expect(translator.calls.isEmpty)
        #expect(controller.meetings[0].segments[1].translatedText == nil)

        // Bulk translating untranslated segments must translate only the Korean remote line, not the English mic line.
        await controller.translateUntranslatedSegments(in: meeting.id)
        #expect(translator.calls.count == 1)
        #expect(translator.calls[0].locale == "ko_KR")
        #expect(translator.calls[0].text == remoteSeg.text)
        #expect(controller.meetings[0].segments[0].translatedText == "EN[ko_KR:\(remoteSeg.text)]")
        #expect(controller.meetings[0].segments[1].translatedText == nil)
    }

    // MARK: - 6. Acoustic Echo Final Mic Line Retained in microphoneEchoes & Recoverable

    @Test func acousticEchoFinalMicLineIsArchivedAndRecoverableViaToggleMicrophoneEchoes() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir)
        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture())

        let remoteSpeaker = SpeakerProfile(label: "Speaker 1", colorHex: SpeakerProfile.palette[0])
        let remoteSeg = TranscriptSegment(
            speakerId: remoteSpeaker.id,
            text: "Let us finalize the release schedule.",
            startTime: 1,
            endTime: 4,
            source: .remoteCall
        )
        let meeting = MeetingRecord(title: "Acoustic Echo Retention", speakers: [remoteSpeaker], segments: [remoteSeg])
        controller.meetings = [meeting]
        controller.activeMeetingID = meeting.id
        controller.phase = .recording(.liveCall)

        let echoEvent = LiveTranscriptionEvent(
            text: "Let us finalize the release schedule.",
            startTime: 1.05,
            endTime: 4.05,
            isFinal: true,
            confidence: 0.92,
            utterance: 1
        )
        await controller.injectMicrophoneTranscriptionEventForTesting(echoEvent, acousticEcho: .echo)

        // Line is hidden from active transcript, but archived in microphoneEchoes (not silently dropped).
        #expect(controller.meetings[0].segments.count == 1)
        let echoes = try #require(controller.meetings[0].microphoneEchoes)
        #expect(!echoes.restored)
        #expect(echoes.lines.count == 1)
        #expect(echoes.lines[0].source == .localMicrophone)
        #expect(echoes.lines[0].text == "Let us finalize the release schedule.")

        // Once stopped, "Show original" (toggleMicrophoneEchoes) brings the archived line back.
        controller.activeMeetingID = nil
        controller.phase = .idle
        controller.toggleMicrophoneEchoes(meetingID: meeting.id)

        #expect(controller.meetings[0].microphoneEchoes?.restored == true)
        #expect(controller.meetings[0].segments.contains { $0.source == .localMicrophone && $0.text == "Let us finalize the release schedule." })
    }

    // MARK: - 7. Async Startup Loading, Echo Sweep Caching, Unreadable Files & Search Version

    @Test func asyncStartupLoadingSkipsEchoSweepWhenVersionMatchesAndReportsUnreadableFiles() async throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir)
        let remote = SpeakerProfile(label: "Speaker 1", colorHex: SpeakerProfile.palette[0])
        let local = SpeakerProfile(label: "Room Speaker 1", colorHex: SpeakerProfile.localUserColorHex)
        let remoteSeg = TranscriptSegment(speakerId: remote.id, text: "We should ship the new onboarding flow on Monday.", startTime: 2, endTime: 6, source: .remoteCall)
        let echoSeg = TranscriptSegment(speakerId: local.id, text: "We should ship the new onboarding flow on Monday.", startTime: 2.05, endTime: 6.05, source: .localMicrophone)

        // Meeting A already has currentEchoSweepVersion -> startup echo sweep MUST be skipped.
        let swept = MeetingRecord(
            title: "Already Swept",
            createdAt: Date(timeIntervalSince1970: 200),
            endedAt: Date(timeIntervalSince1970: 260),
            speakers: [remote, local],
            segments: [remoteSeg, echoSeg],
            echoSweepVersion: MeetingController.currentEchoSweepVersion
        )
        // Meeting B has echoSweepVersion == nil -> startup echo sweep MUST run once and stamp the version.
        let unswept = MeetingRecord(
            title: "Needs Sweep",
            createdAt: Date(timeIntervalSince1970: 100),
            endedAt: Date(timeIntervalSince1970: 160),
            speakers: [remote, local],
            segments: [remoteSeg, echoSeg],
            echoSweepVersion: nil
        )
        store.save(swept)
        store.save(unswept)
        store.flushNow()

        // Drop a corrupt meeting JSON alongside valid meetings.
        let corruptURL = dir.appendingPathComponent("broken.json")
        try Data("{not valid json".utf8).write(to: corruptURL)

        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture(), loadAsync: true)
        #expect(controller.isLoadingArchive)

        let deadline = Date().addingTimeInterval(5)
        while controller.isLoadingArchive && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!controller.isLoadingArchive)
        #expect(controller.unreadableMeetingFiles.map(\.lastPathComponent) == ["broken.json"])
        #expect(controller.storeDirectoryError == nil)

        let loadedSwept = try #require(controller.meetings.first { $0.id == swept.id })
        let loadedUnswept = try #require(controller.meetings.first { $0.id == unswept.id })
        // Already swept meeting kept both segments (echo pass was skipped).
        #expect(loadedSwept.segments.count == 2)
        // Unswept meeting had its echo hidden and echoSweepVersion stamped.
        #expect(loadedUnswept.segments.count == 1)
        #expect(loadedUnswept.microphoneEchoes?.lines.count == 1)
        #expect(loadedUnswept.echoSweepVersion == MeetingController.currentEchoSweepVersion)

        // Dismissing unreadable notice clears the list.
        controller.dismissUnreadableMeetingsNotice()
        #expect(controller.unreadableMeetingFiles.isEmpty)

        // searchContentVersion increments on meeting mutations, not on unrelated published state.
        let versionBefore = controller.searchContentVersion
        controller.errorBanner = "Unrelated banner"
        #expect(controller.searchContentVersion == versionBefore)
        controller.updateMeetingTitle(meetingID: swept.id, newTitle: "Renamed Meeting")
        #expect(controller.searchContentVersion > versionBefore)
    }

    // MARK: - 8. Corrupt Voice Library Recovery

    @Test func resetCorruptVoiceLibraryQuarantinesCorruptPlistAndClearsLoadError() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir)
        let voicesDir = store.voiceProfileStore.directoryURL
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        let plistURL = voicesDir.appendingPathComponent("wespeaker-v1.plist")
        try Data("not a valid plist".utf8).write(to: plistURL)

        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture())
        #expect(controller.recognition.loadError != nil)
        #expect(controller.errorBanner == controller.recognition.loadError)

        try controller.resetCorruptVoiceLibrary()
        #expect(controller.recognition.loadError == nil)
        #expect(controller.errorBanner == nil)
        #expect(!FileManager.default.fileExists(atPath: plistURL.path))

        let quarantined = try FileManager.default.contentsOfDirectory(at: voicesDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("wespeaker-v1.corrupt-") }
        #expect(quarantined.count == 1)
    }

    // MARK: - 9. Live Summary Stability (No Cancellation of In-Flight Task & No AI->Local Flip)

    @Test func summaryRefreshQueuesPendingRunWithoutCancellingInFlightAndNeverFlipsAIToLocalWhileRecording() async throws {
        final class RefinerState: @unchecked Sendable {
            private let lock = NSLock()
            var startedProcessed: [Int] = []
            var cancelledCount = 0
            var failNext = false

            func recordStart(_ processed: Int) -> Bool {
                lock.withLock {
                    startedProcessed.append(processed)
                    return failNext
                }
            }

            func recordCancel() {
                lock.withLock { cancelledCount += 1 }
            }

            func setFailNext(_ value: Bool) {
                lock.withLock { failNext = value }
            }
        }

        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let controller = MeetingController(store: MeetingStore(directoryURL: dir), systemTap: NoOpCapture(), microphone: NoOpCapture())
        controller.summaryRefreshInterval = .seconds(1)
        controller.useOnDeviceSummaryModel = true

        let state = RefinerState()
        controller.summaryRefinerOverride = { input in
            let shouldFail = state.recordStart(input.local.processed)
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                state.recordCancel()
                return .skipped(reason: "cancelled")
            }
            if shouldFail {
                return .failed(reason: "Simulated temporary Apple Intelligence error")
            }
            return .refined(RecordingSummary(
                focus: "AI summary through \(input.local.processed)",
                purpose: input.local.purpose,
                topics: input.local.topics,
                processed: input.local.processed,
                lastID: input.local.lastID,
                source: .appleIntelligence,
                omittedCount: 0
            ))
        }

        let alex = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
        let sam = SpeakerProfile(label: "Sam", colorHex: SpeakerProfile.palette[1])
        let initialSegments = [
            TranscriptSegment(speakerId: alex.id, text: "Our goal is to stabilize the Q4 billing launch.", startTime: 0, endTime: 4),
            TranscriptSegment(speakerId: sam.id, text: "The webhook pipeline passed load testing yesterday.", startTime: 5, endTime: 9)
        ]
        var meeting = MeetingRecord(title: "Live Summary Stability", speakers: [alex, sam], segments: initialSegments)
        let initialNotes = MeetingNotes.updating(nil, from: meeting, english: false)
        let initialInput = SummaryInput(meeting: meeting, notes: initialNotes)
        // Start with an already-displayed Apple Intelligence summary.
        meeting.topicSummary = RecordingSummary(
            focus: "Initial AI summary",
            purpose: initialInput.local.purpose,
            topics: initialInput.local.topics,
            processed: initialSegments.count,
            lastID: initialSegments.last?.id,
            source: .appleIntelligence,
            omittedCount: 0
        )

        controller.meetings = [meeting]
        controller.selectedMeetingID = meeting.id
        controller.activeMeetingID = meeting.id
        controller.phase = .recording(.liveCall)

        // Append segment 3 and trigger refreshSummary.
        controller.meetings[0].segments.append(
            TranscriptSegment(speakerId: alex.id, text: "We decided to freeze schema changes until Monday.", startTime: 10, endTime: 14)
        )
        controller.refreshSummary(for: meeting.id)

        // Wait briefly so the first refinement task is in flight, then append segment 4 and trigger refresh again.
        try await Task.sleep(for: .milliseconds(40))
        controller.meetings[0].segments.append(
            TranscriptSegment(speakerId: sam.id, text: "I will publish the release notes by Thursday.", startTime: 15, endTime: 19)
        )
        controller.refreshSummary(for: meeting.id)

        // Even after fallbackDelay (250 ms) elapses while task 3 is still in flight, summary must NEVER flip to .local.
        try await Task.sleep(for: .milliseconds(240))
        #expect(controller.meetings[0].topicSummary?.source == .appleIntelligence)

        // Wait for both the in-flight run (3) and queued pending run (4) to complete.
        await controller.drainSummary(for: meeting.id)

        #expect(state.cancelledCount == 0)
        #expect(state.startedProcessed == [3, 4])
        #expect(controller.meetings[0].topicSummary?.source == .appleIntelligence)
        #expect(controller.meetings[0].topicSummary?.processed == 4)

        // If a subsequent live refinement fails while an AI summary is already displayed, do NOT downgrade to .local.
        state.setFailNext(true)
        controller.meetings[0].segments.append(
            TranscriptSegment(speakerId: alex.id, text: "We approved the iPad checkout hotfix.", startTime: 20, endTime: 24)
        )
        await controller.drainSummary(for: meeting.id)
        #expect(controller.meetings[0].topicSummary?.source == .appleIntelligence)

        // Selecting a saved meeting with a local-only summary automatically refines it with Apple Intelligence.
        controller.activeMeetingID = nil
        controller.phase = .idle
        state.setFailNext(false)
        var localOnlyMeeting = MeetingRecord(title: "Offline Saved Call", speakers: [alex, sam], segments: initialSegments)
        localOnlyMeeting.topicSummary = initialInput.local
        #expect(localOnlyMeeting.topicSummary?.isLocalOnly == true)
        controller.meetings.append(localOnlyMeeting)
        controller.selectedMeetingID = localOnlyMeeting.id
        await controller.drainSummary(for: localOnlyMeeting.id)
        let refinedSaved = try #require(controller.meetings.first { $0.id == localOnlyMeeting.id }?.topicSummary)
        #expect(refinedSaved.source == .appleIntelligence)
    }

    // MARK: - 10. Bilingual English Mic Lines Excluded From Untranslated Count & Analyzed by Notes

    @Test func bilingualEnglishMicLinesAreNotCountedUntranslatedAndProduceNotes() throws {
        let remoteSpeaker = SpeakerProfile(label: "Zosia", colorHex: SpeakerProfile.palette[0])
        let localSpeaker = SpeakerProfile(label: "Room Speaker 1", colorHex: SpeakerProfile.localUserColorHex)
        let remoteSeg = TranscriptSegment(
            speakerId: remoteSpeaker.id,
            text: "Zdecydowaliśmy o starcie w piątek.",
            startTime: 1,
            endTime: 4,
            source: .remoteCall
        )
        let micSeg = TranscriptSegment(
            speakerId: localSpeaker.id,
            text: "I will send the budget report to finance by Thursday.",
            startTime: 5,
            endTime: 9,
            source: .localMicrophone
        )
        let meeting = MeetingRecord(
            title: "Polish Call + English Mic",
            speakers: [remoteSpeaker, localSpeaker],
            segments: [remoteSeg, micSeg],
            languageIdentifier: "pl_PL",
            microphoneLanguageIdentifier: "en_US"
        )

        #expect(meeting.needsEnglishTranslation(remoteSeg))
        #expect(!meeting.needsEnglishTranslation(micSeg))
        #expect(meeting.untranslatedNonEnglishSegmentCount == 1)

        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        #expect(notes.skippedNonEnglishCount == 1)
        #expect(notes.active(.action).count == 1)
        #expect(notes.active(.action)[0].text.localizedCaseInsensitiveContains("budget report"))
    }

    // MARK: - 11. Reassigning Last Unidentified Line Prunes Empty Unidentified Speaker

    @Test func assigningLastUnidentifiedLineRemovesEmptyUnidentifiedSpeaker() throws {
        let dir = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = MeetingStore(directoryURL: dir)
        let controller = MeetingController(store: store, systemTap: NoOpCapture(), microphone: NoOpCapture())

        let anna = SpeakerProfile(label: "Anna", colorHex: SpeakerProfile.palette[0], segmentCount: 1, totalSpeakingSeconds: 4)
        var unid = SpeakerProfile(label: "Unidentified", colorHex: SpeakerProfile.palette[1], segmentCount: 2, totalSpeakingSeconds: 8)
        unid.isUnidentified = true

        let s1 = TranscriptSegment(speakerId: anna.id, text: "Let us review the plan.", startTime: 0, endTime: 4)
        let s2 = TranscriptSegment(speakerId: unid.id, text: "First unidentified line.", startTime: 5, endTime: 9)
        let s3 = TranscriptSegment(speakerId: unid.id, text: "Second unidentified line.", startTime: 10, endTime: 14)

        let meeting = MeetingRecord(title: "Unidentified Cleanup", speakers: [anna, unid], segments: [s1, s2, s3])
        controller.meetings = [meeting]

        // Naming the first unidentified line keeps Unidentified because s3 still belongs to it.
        controller.assignUnidentifiedLine(meetingID: meeting.id, segmentID: s2.id, name: "Jordan")
        #expect(controller.meetings[0].speakers.contains { $0.isUnidentified == true })
        #expect(controller.meetings[0].speakers.contains { $0.label == "Jordan" && $0.segmentCount == 1 })

        // Naming the last unidentified line prunes the empty Unidentified speaker chip.
        controller.assignUnidentifiedLine(meetingID: meeting.id, segmentID: s3.id, name: "Jordan")
        #expect(!controller.meetings[0].speakers.contains { $0.isUnidentified == true })
        #expect(controller.meetings[0].speakers.contains { $0.label == "Jordan" && $0.segmentCount == 2 })
    }
}
