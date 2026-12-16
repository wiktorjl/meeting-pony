import Foundation
import Testing
@testable import MeetingPony

private struct StubLiveTranslator: LiveTextTranslating {
    let mapping: @Sendable (String, String) -> String

    func availability(for localeIdentifier: String) async -> (sourceIdentifier: String?, state: TranslationAvailabilityState) {
        if SupportedSpeechLanguage.isEnglishLocale(localeIdentifier) {
            return (nil, .alreadyEnglish)
        }
        return (Locale(identifier: localeIdentifier).language.minimalIdentifier, .installed)
    }

    func translate(_ text: String, fromLocale localeIdentifier: String) async throws -> String {
        mapping(text, localeIdentifier)
    }
}

struct LiveTranslationTests {
    @Test func languageCatalogSupportsAllSpeechLocalesIncludingPolishAndKorean() async throws {
        let languages = await SpeechLanguageCatalog.loadSupportedLanguages()
        #expect(languages.count >= 30)
        #expect(languages.first?.id == "en_US")

        let korean = try #require(languages.first { $0.id == "ko_KR" })
        #expect(korean.supportsSpeechTranscriber)
        #expect(korean.translationState.canTranslateToEnglish)
        #expect(korean.translationSourceIdentifier != nil)
        #expect(korean.shortName == "Korean")

        let polish = try #require(languages.first { $0.id == "pl_PL" })
        #expect(polish.translationState.canTranslateToEnglish)
        #expect(polish.translationSourceIdentifier != nil)
        #expect(polish.shortName == "Polish")

        // Verify fallback language-code resolution for Cantonese (`yue_CN` -> `yue`)
        if let cantonese = languages.first(where: { $0.id == "yue_CN" }) {
            #expect(cantonese.translationState.canTranslateToEnglish)
            #expect(cantonese.translationSourceIdentifier == "yue")
        }
    }

    @Test func englishOnlyFormattingExportCoalescingAndBackwardCompatibleDecoding() throws {
        let speakerA = SpeakerProfile(label: "Minji", colorHex: SpeakerProfile.palette[0])
        let speakerB = SpeakerProfile(label: "Zosia", colorHex: SpeakerProfile.palette[1])

        var meeting = MeetingRecord(
            title: "Bilingual Sync",
            sourceName: "Zoom",
            speakers: [speakerA, speakerB],
            segments: [
                TranscriptSegment(
                    speakerId: speakerA.id,
                    text: "안녕하세요, 오늘 회의 시작하겠습니다.",
                    translatedText: "Hello, let's start today's meeting.",
                    startTime: 1,
                    endTime: 4
                ),
                TranscriptSegment(
                    speakerId: speakerA.id,
                    text: "일정을 확인해 주세요.",
                    translatedText: "Please check the schedule.",
                    startTime: 5,
                    endTime: 7
                ),
                TranscriptSegment(
                    speakerId: speakerB.id,
                    text: "Czy możemy przesunąć termin na wtorek?",
                    translatedText: "Can we move the deadline to Tuesday?",
                    startTime: 8,
                    endTime: 12
                )
            ],
            languageIdentifier: "ko_KR",
            translationTargetLanguage: "en"
        )

        meeting.coalesceSpeakerTurns()
        #expect(meeting.segments.count == 2)
        #expect(meeting.segments[0].text == "안녕하세요, 오늘 회의 시작하겠습니다. 일정을 확인해 주세요.")
        #expect(meeting.segments[0].translatedText == "Hello, let's start today's meeting. Please check the schedule.")
        #expect(meeting.segments[0].displayText(englishOnly: true) == "Hello, let's start today's meeting. Please check the schedule.")
        #expect(meeting.segments[0].displayText(englishOnly: false) == "안녕하세요, 오늘 회의 시작하겠습니다. 일정을 확인해 주세요.")
        #expect(meeting.segments[0].matchesSearch("schedule"))
        #expect(meeting.segments[0].matchesSearch("일정"))

        let englishPlain = meeting.formattedTranscriptText(englishOnly: true)
        #expect(englishPlain.contains("Hello, let's start today's meeting."))
        #expect(englishPlain.contains("Can we move the deadline to Tuesday?"))
        #expect(!englishPlain.contains("안녕하세요"))
        #expect(!englishPlain.contains("wtorek"))

        let bilingualPlain = meeting.formattedTranscriptText(englishOnly: false)
        #expect(bilingualPlain.contains("안녕하세요"))
        #expect(bilingualPlain.contains("Hello, let's start today's meeting."))

        let englishMD = meeting.exportMarkdown(englishOnly: true)
        #expect(englishMD.contains("Korean (South Korea) → English"))
        #expect(englishMD.contains("Can we move the deadline to Tuesday?"))
        #expect(!englishMD.contains("Czy możemy"))

        let bilingualMD = meeting.exportMarkdown(englishOnly: false)
        #expect(bilingualMD.contains("Czy możemy przesunąć termin na wtorek?"))
        #expect(bilingualMD.contains("> Can we move the deadline to Tuesday?"))

        // Round-trip persistence
        let encoded = try JSONEncoder().encode(meeting)
        let decoded = try JSONDecoder().decode(MeetingRecord.self, from: encoded)
        #expect(decoded.languageIdentifier == "ko_KR")
        #expect(decoded.translationTargetLanguage == "en")
        #expect(decoded.segments == meeting.segments)
    }

    @MainActor
    @Test func englishOnlyTogglePersistsAndEditingUpdatesTranslations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "com.meetingpony.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let stub = StubLiveTranslator { text, _ in
            "EN[\(text)]"
        }

        let store = MeetingStore(directoryURL: directory)
        let controller = MeetingController(store: store, zoomDefaults: defaults, translator: stub)
        controller.selectedLanguageIdentifier = "pl_PL"
        controller.liveTranslateToEnglish = true
        controller.englishOnlyTranscript = true

        let reloadedController = MeetingController(store: store, zoomDefaults: defaults, translator: stub)
        #expect(reloadedController.selectedLanguageIdentifier == "pl_PL")
        #expect(reloadedController.liveTranslateToEnglish == true)
        #expect(reloadedController.englishOnlyTranscript == true)

        let speaker = SpeakerProfile(label: "Zosia", colorHex: SpeakerProfile.palette[0])
        let segment = TranscriptSegment(
            speakerId: speaker.id,
            text: "Cześć wszystkim",
            translatedText: "Hello everyone",
            startTime: 0,
            endTime: 2
        )
        let meeting = MeetingRecord(
            speakers: [speaker],
            segments: [segment],
            languageIdentifier: "pl_PL",
            translationTargetLanguage: "en"
        )
        controller.meetings = [meeting]

        // Editing the English translation directly leaves original untouched and supports undo
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        controller.correctTranscript(
            meetingID: meeting.id,
            segmentID: segment.id,
            replacing: "Hello everyone",
            with: "Hi everybody",
            editingTranslation: true,
            undoManager: undo
        )
        undo.endUndoGrouping()
        #expect(controller.meetings[0].segments[0].text == "Cześć wszystkim")
        #expect(controller.meetings[0].segments[0].translatedText == "Hi everybody")
        undo.undo()
        #expect(controller.meetings[0].segments[0].translatedText == "Hello everyone")

        // Editing original text re-translates automatically
        controller.correctTranscript(
            meetingID: meeting.id,
            segmentID: segment.id,
            replacing: "Cześć wszystkim",
            with: "Dzień dobry wszystkim",
            editingTranslation: false
        )
        await controller.drainPendingTranslations()
        #expect(controller.meetings[0].segments[0].text == "Dzień dobry wszystkim")
        #expect(controller.meetings[0].segments[0].translatedText == "EN[Dzień dobry wszystkim]")
    }

    /// End-to-end on-device Korean speech recognition + live Apple Translation to English.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func koreanLiveTranscriptionAndOnDeviceTranslation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wavURL = directory.appendingPathComponent("korean_meeting.wav")
        try synthesizeSpeech(
            voice: "Yuna",
            text: "안녕하세요 여러분, 오늘 회의에서는 새로운 기능 출시 일정을 논의하겠습니다. 다음 주 화요일까지 준비할 수 있을까요?",
            outputURL: wavURL
        )

        let store = MeetingStore(directoryURL: directory.appendingPathComponent("meetings"))
        let controller = MeetingController(store: store)
        controller.selectedLanguageIdentifier = "ko_KR"
        controller.liveTranslateToEnglish = true
        controller.englishOnlyTranscript = true

        let meeting = try await importAndWait(wavURL, using: controller)
        #expect(meeting.languageIdentifier == "ko_KR")
        #expect(!meeting.segments.isEmpty)

        let originalText = meeting.segments.map(\.text).joined(separator: " ")
        #expect(originalText.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) },
                "Expected Korean Hangul transcript, got: \(originalText)")

        let (_, koState) = await AppleLiveTranslator().availability(for: "ko_KR")
        if koState == .installed {
            #expect(meeting.hasTranslations)
            let englishOnly = meeting.formattedTranscriptText(englishOnly: true)
            #expect(!englishOnly.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) },
                    "English-only transcript should not contain Hangul: \(englishOnly)")
            let lower = englishOnly.lowercased()
            #expect(lower.contains("meeting") || lower.contains("hello") || lower.contains("tuesday") || lower.contains("schedule"),
                    "Expected English translation of Korean speech, got: \(englishOnly)")
        }
    }

    /// End-to-end on-device Polish speech recognition (`DictationTranscriber` fallback) + live translation pipeline.
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEETINGPONY_TEST_MODELS"] == "1"))
    func polishLiveTranscriptionAndTranslationPipeline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wavURL = directory.appendingPathComponent("polish_meeting.wav")
        try synthesizeSpeech(
            voice: "Zosia",
            text: "Cześć wszystkim, dzisiaj omówimy plan wdrożenia nowej funkcji. Czy możemy przesunąć termin na wtorek?",
            outputURL: wavURL
        )

        let (_, plState) = await AppleLiveTranslator().availability(for: "pl_PL")

        // 1. Real on-device Polish speech recognition with AppleLiveTranslator
        let store1 = MeetingStore(directoryURL: directory.appendingPathComponent("meetings_real"))
        let realController = MeetingController(store: store1)
        realController.selectedLanguageIdentifier = "pl_PL"
        realController.liveTranslateToEnglish = true
        realController.englishOnlyTranscript = true

        let realMeeting = try await importAndWait(wavURL, using: realController)
        #expect(realMeeting.languageIdentifier == "pl_PL")
        #expect(!realMeeting.segments.isEmpty)

        let polishText = realMeeting.segments.map(\.text).joined(separator: " ").lowercased()
        #expect(polishText.contains("plan") || polishText.contains("wtorek") || polishText.contains("termin") || polishText.contains("funkcji"),
                "Expected Polish transcript from DictationTranscriber fallback, got: \(polishText)")

        if plState == .installed {
            #expect(realMeeting.hasTranslations)
            let englishOnly = realMeeting.formattedTranscriptText(englishOnly: true).lowercased()
            #expect(englishOnly.contains("tuesday") || englishOnly.contains("deadline") || englishOnly.contains("plan") || englishOnly.contains("feature"),
                    "Expected English translation of Polish speech, got: \(englishOnly)")
        } else {
            // When the macOS Polish translation pack is not yet downloaded, recording still succeeds and surfaces a non-fatal download notice.
            #expect(realController.translationPackNotice != nil)

            // 2. Also verify the full Polish live translation + English-only flow end-to-end with an installed translator stub.
            let stub = StubLiveTranslator { text, locale in
                #expect(locale == "pl_PL")
                return "Hello everyone, today we will discuss the launch plan for the new feature. Can we move the deadline to Tuesday? (from: \(text.count) chars)"
            }
            let store2 = MeetingStore(directoryURL: directory.appendingPathComponent("meetings_stub"))
            let stubController = MeetingController(store: store2, translator: stub)
            stubController.selectedLanguageIdentifier = "pl_PL"
            stubController.liveTranslateToEnglish = true
            stubController.englishOnlyTranscript = true

            let translatedMeeting = try await importAndWait(wavURL, using: stubController)
            #expect(translatedMeeting.hasTranslations)
            let englishOnly = translatedMeeting.formattedTranscriptText(englishOnly: true)
            #expect(englishOnly.contains("move the deadline to Tuesday"))
            #expect(!englishOnly.lowercased().contains("wtorek"))
        }
    }

    // MARK: - Helpers

    private func synthesizeSpeech(voice: String, text: String, outputURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", outputURL.path, "--data-format=LEI16@16000", text]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "macOS say failed for voice \(voice)")
    }

    @MainActor
    private func importAndWait(_ file: URL, using controller: MeetingController) async throws -> MeetingRecord {
        controller.importAudioFile(at: file)
        let deadline = Date().addingTimeInterval(120)
        while controller.phase.isBusy && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(controller.phase == .idle)
        try #require(controller.errorBanner == nil)
        return try #require(controller.selectedMeeting)
    }
}
