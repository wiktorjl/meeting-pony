import AVFoundation
import Darwin
import Foundation
import Testing
@testable import MeetingPony

struct DataAndIOFixTests {
    private func temporaryFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func setMode(_ mode: Int, of folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
    }

    private func makeWAVFile(in directory: URL, name: String = "\(UUID().uuidString).wav", seconds: Double) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(max(0, Int((seconds * 16_000).rounded())))
        if frames > 0 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            for i in 0..<Int(frames) {
                buffer.floatChannelData![0][i] = 0.1 * Float(sin(Double(i) * 0.2))
            }
            try file.write(from: buffer)
        }
        return url
    }

    private func makeVoiceProfile(_ name: String, id: UUID = UUID()) -> RememberedSpeaker {
        RememberedSpeaker(
            id: id,
            name: name,
            voice: VoiceEmbedding(Array(repeating: 1, count: 256))!,
            confirmations: 1
        )
    }

    // MARK: - 1. MeetingStore Failed Save Re-Enqueue, Backoff Retry & Recovery

    @MainActor
    @Test func failedSaveIsReEnqueuedAndRecoversOnRetry() async throws {
        @MainActor final class Tracker {
            var failures: [String] = []
            var succeededCount = 0
            var stateTransitions: [String?] = []
        }

        let directory = temporaryFolder()
        let store = MeetingStore(directoryURL: directory, retryBaseDelay: 0.05, retryMaxDelay: 0.2)
        defer {
            try? setMode(0o700, of: directory)
            try? FileManager.default.removeItem(at: directory)
        }

        let tracker = Tracker()
        store.onWriteFailure { tracker.failures.append($0) }
        store.onSaveSucceeded { tracker.succeededCount += 1 }
        store.onErrorStateChanged { tracker.stateTransitions.append($0) }

        let meeting = MeetingRecord(title: "Quarterly Review", endedAt: Date())
        try setMode(0o500, of: directory)
        store.save(meeting)
        let errors = store.flushNow()

        #expect(errors[meeting.id] != nil)
        #expect(store.hasPendingFailedSaves)
        #expect(store.lastSaveError?.contains("Quarterly Review") == true)

        // Restore write permissions and wait for the scheduled backoff retry to succeed.
        try setMode(0o700, of: directory)
        for _ in 0..<100 where store.hasPendingFailedSaves || tracker.succeededCount == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(!store.hasPendingFailedSaves)
        #expect(store.lastSaveError == nil)
        #expect(!tracker.failures.isEmpty)
        #expect(tracker.succeededCount == 1)
        let lastState = try #require(tracker.stateTransitions.last)
        #expect(lastState == nil)
        #expect(store.loadAll().map(\.id) == [meeting.id])
    }

    @Test func newerPendingVersionIsNotClobberedByFailedFlush() throws {
        let directory = temporaryFolder()
        let store = MeetingStore(directoryURL: directory, retryBaseDelay: 5.0, retryMaxDelay: 30.0)
        defer {
            try? setMode(0o700, of: directory)
            try? FileManager.default.removeItem(at: directory)
        }

        var meeting = MeetingRecord(title: "Version 1", endedAt: Date())
        try setMode(0o500, of: directory)
        store.save(meeting)
        #expect(!store.flushNow().isEmpty)

        // Queue a newer version while v1 is re-enqueued after failure.
        meeting.title = "Version 2"
        store.save(meeting)

        try setMode(0o700, of: directory)
        #expect(store.flushNow().isEmpty)
        #expect(store.loadAll().first?.title == "Version 2")
    }

    // MARK: - 2. InstanceLock Mutual Exclusion & Release

    @Test func instanceLockEnforcesMutualExclusionAndReleasesCleanly() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try #require(InstanceLock.acquire(in: directory))
        #expect(InstanceLock.holderPID(in: directory) == getpid())

        // A second acquire in the same directory must fail while the first lock is held.
        #expect(InstanceLock.acquire(in: directory) == nil)

        first.release()
        #expect(InstanceLock.holderPID(in: directory) == nil)

        // Once released, a new acquire succeeds (and deinit releases it automatically).
        do {
            let second = try #require(InstanceLock.acquire(in: directory))
            #expect(InstanceLock.holderPID(in: directory) == getpid())
            #expect(InstanceLock.acquire(in: directory) == nil)
            _ = second
        }

        let third = try #require(InstanceLock.acquire(in: directory))
        third.release()
    }

    // MARK: - 3. Lenient Decoding & LoadReport

    @Test func lenientDecodingSurvivesCorruptEchoesAndUnknownEnumValues() throws {
        let meetingID = UUID()
        let speakerID = UUID()
        let linkedProfileID = UUID()
        let segmentID = UUID()

        let json = """
        {
          "id": "\(meetingID.uuidString)",
          "title": "Forward Compat Sync",
          "createdAt": "2026-01-15T10:00:00Z",
          "endedAt": "2026-01-15T10:30:00Z",
          "durationSeconds": 1800,
          "sourceName": "System Audio",
          "speakers": [
            {
              "id": "\(speakerID.uuidString)",
              "label": "Jordan",
              "colorHex": "#FF5500",
              "isLocalUser": false,
              "segmentCount": 1,
              "totalSpeakingSeconds": 5,
              "profileLink": { "futureLinkKind": { "_0": "\(linkedProfileID.uuidString)" } }
            }
          ],
          "segments": [
            {
              "id": "\(segmentID.uuidString)",
              "speakerId": "\(speakerID.uuidString)",
              "text": "Still readable despite unknown fields.",
              "startTime": 1,
              "endTime": 6,
              "timestamp": "2026-01-15T10:00:01Z",
              "source": "futureHologramChannel"
            }
          ],
          "microphoneEchoes": { "lines": "corrupt-not-an-array" },
          "qaHistory": [],
          "tags": []
        }
        """

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MeetingRecord.self, from: Data(json.utf8))

        #expect(decoded.id == meetingID)
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.microphoneEchoes == nil)
        #expect(decoded.speakers.first?.profileLink == .unlinked)
        #expect(decoded.segments.first?.source == .remoteCall)
        #expect(decoded.segments.first?.text == "Still readable despite unknown fields.")
    }

    @Test func speakerLinkRoundTripsAllKnownCasesAndPreservesNil() throws {
        let idA = UUID()
        let idB = UUID()
        var sLinked = SpeakerProfile(label: "A", colorHex: "#FF5500")
        sLinked.profileLink = .linked(idA)
        var sNameOnly = SpeakerProfile(label: "B", colorHex: "#2D7FF9")
        sNameOnly.profileLink = .nameOnly(idB)
        var sUnlinked = SpeakerProfile(label: "C", colorHex: "#EAB308")
        sUnlinked.profileLink = .unlinked
        var sLegacy = SpeakerProfile(label: "D", colorHex: "#22C55E")
        sLegacy.profileLink = nil

        let meeting = MeetingRecord(speakers: [sLinked, sNameOnly, sUnlinked, sLegacy])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reloaded = try decoder.decode(MeetingRecord.self, from: encoder.encode(meeting))

        #expect(reloaded.speakers[0].profileLink == .linked(idA))
        #expect(reloaded.speakers[1].profileLink == .nameOnly(idB))
        #expect(reloaded.speakers[2].profileLink == .unlinked)
        #expect(reloaded.speakers[3].profileLink == nil)
    }

    @Test func loadAllWithReportReportsUnreadableFilesWithoutDroppingValidOnes() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory)

        let good = MeetingRecord(title: "Good Meeting", endedAt: Date())
        store.save(good)
        #expect(store.flushNow().isEmpty)

        let corruptURL = directory.appendingPathComponent("broken.json")
        try Data("{not valid json".utf8).write(to: corruptURL)

        let report = store.loadAllWithReport()
        #expect(report.directoryError == nil)
        #expect(report.hasProblems)
        #expect(report.meetings.map(\.id) == [good.id])
        #expect(report.unreadableFiles.map(\.lastPathComponent) == ["broken.json"])
    }

    // MARK: - 4. Schema Version Forward Compatibility Protection

    @Test func storeRefusesToOverwriteNewerSchemaFiles() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingStore(directoryURL: directory, retryBaseDelay: 30, retryMaxDelay: 30)

        let futureID = UUID()
        let futureURL = directory.appendingPathComponent("\(futureID.uuidString).json")
        let futureJSON = """
        {
          "id": "\(futureID.uuidString)",
          "title": "Future Meeting",
          "createdAt": "2026-06-01T12:00:00Z",
          "durationSeconds": 60,
          "sourceName": "System Audio",
          "speakers": [],
          "segments": [],
          "qaHistory": [],
          "tags": [],
          "schemaVersion": 99,
          "futureOnlyField": "do-not-lose-me"
        }
        """
        try Data(futureJSON.utf8).write(to: futureURL)

        // Attempting to save a lower-schema record over the v99 file must fail and leave disk untouched.
        let olderOverwrite = MeetingRecord(id: futureID, title: "Modified by Old App")
        store.save(olderOverwrite)
        let errors = store.flushNow()
        let error = try #require(errors[futureID] as? MeetingStoreError)
        #expect(error == .newerSchemaVersion(fileVersion: 99, supportedVersion: MeetingRecord.currentSchemaVersion))

        let onDisk = try String(contentsOf: futureURL, encoding: .utf8)
        #expect(onDisk.contains("futureOnlyField"))
        #expect(onDisk.contains("do-not-lose-me"))

        // Saving an in-memory record whose own schemaVersion exceeds supported version also fails.
        let inMemoryFuture = MeetingRecord(title: "Loaded Future", schemaVersion: 42)
        store.save(inMemoryFuture)
        let memErrors = store.flushNow()
        let memError = try #require(memErrors[inMemoryFuture.id] as? MeetingStoreError)
        #expect(memError == .newerSchemaVersion(fileVersion: 42, supportedVersion: MeetingRecord.currentSchemaVersion))
    }

    // MARK: - 5. VoiceProfileStore Corrupt Library Quarantine

    @Test func voiceProfileStoreQuarantinesCorruptLibraryWithoutDataLoss() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(directoryURL: directory)

        #expect(!store.isCorrupt)
        #expect(store.loadError == nil)
        #expect(try store.quarantineCorruptLibrary() == nil)

        // Healthy library is not quarantined.
        let sarah = makeVoiceProfile("Sarah")
        try store.save([sarah])
        #expect(!store.isCorrupt)
        #expect(try store.quarantineCorruptLibrary() == nil)

        // Corrupt the plist on disk.
        let plistURL = directory.appendingPathComponent("wespeaker-v1.plist")
        let corruptBytes = Data("not-a-valid-plist".utf8)
        try corruptBytes.write(to: plistURL)

        #expect(store.isCorrupt)
        #expect(store.loadError != nil)

        let quarantined = try store.quarantineCorruptLibrary()
        let backupURL = try #require(quarantined)
        #expect(backupURL.lastPathComponent.hasPrefix("wespeaker-v1.corrupt-"))
        #expect(backupURL.pathExtension == "plist")
        #expect(try Data(contentsOf: backupURL) == corruptBytes)
        #expect(!store.isCorrupt)
        #expect(store.loadError == nil)
        #expect(try store.load().isEmpty)

        // Voice features can now save new profiles cleanly.
        let alex = makeVoiceProfile("Alex")
        try store.save([alex])
        #expect(try store.load().map(\.id) == [alex.id])
    }

    // MARK: - 6. SpeakerHistory Dangling Link Repair

    @Test func repairDanglingSpeakerLinksRepairsMergedAndDeletedProfiles() {
        let survivingAlex = makeVoiceProfile("Alex")
        let survivingSam = makeVoiceProfile("Sam")
        let deletedID = UUID()
        let vanishedID = UUID()

        var matchedByName = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
        matchedByName.profileLink = .linked(deletedID)

        var unmatched = SpeakerProfile(label: "Former Teammate", colorHex: SpeakerProfile.palette[1])
        unmatched.profileLink = .linked(vanishedID)

        var placeholder = SpeakerProfile(label: "Speaker 2", colorHex: SpeakerProfile.palette[2])
        placeholder.profileLink = .linked(deletedID)

        var healthy = SpeakerProfile(label: "Sam", colorHex: SpeakerProfile.palette[3])
        healthy.profileLink = .linked(survivingSam.id)

        var echoSpeaker = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[4])
        echoSpeaker.profileLink = .linked(deletedID)

        var meeting = MeetingRecord(
            title: "Standup",
            endedAt: Date(),
            speakers: [matchedByName, unmatched, placeholder, healthy]
        )
        meeting.microphoneEchoes = MicrophoneEchoes(lines: [], speakers: [echoSpeaker], restored: false)

        let changed = meeting.repairDanglingSpeakerLinks(profiles: [survivingAlex, survivingSam])
        #expect(changed)
        #expect(meeting.speakers[0].profileLink == .nameOnly(survivingAlex.id))
        #expect(meeting.speakers[1].profileLink == .unlinked)
        #expect(meeting.speakers[2].profileLink == .unlinked)
        #expect(meeting.speakers[3].profileLink == .linked(survivingSam.id))
        #expect(meeting.microphoneEchoes?.speakers.first?.profileLink == .nameOnly(survivingAlex.id))

        // Running again is a no-op.
        let changedAgain = meeting.repairDanglingSpeakerLinks(profiles: [survivingAlex, survivingSam])
        #expect(!changedAgain)

        // SpeakerHistory also filters dangling links if validProfileIDs is provided.
        var danglingOnly = SpeakerProfile(label: "Ghost", colorHex: SpeakerProfile.palette[0])
        danglingOnly.profileLink = .linked(vanishedID)
        let seg = TranscriptSegment(speakerId: danglingOnly.id, text: "Hello", startTime: 0, endTime: 1)
        let rawMeeting = MeetingRecord(speakers: [danglingOnly], segments: [seg])
        let filteredHistory = SpeakerHistory(meetings: [rawMeeting], validProfileIDs: [survivingAlex.id])
        #expect(filteredHistory.recordings(for: vanishedID).isEmpty)
    }

    // MARK: - 7. AudioFileStreamer Validation & Incomplete Stream Detection

    @Test func validateReadableFileRejectsInvalidEmptyAndZeroFrameFiles() throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Missing file -> user-friendly unreadable error (no raw OSStatus codes).
        let missing = directory.appendingPathComponent("missing.wav")
        do {
            _ = try AudioFileStreamer.validateReadableFile(at: missing)
            Issue.record("Expected unreadable error for missing file")
        } catch let error as AudioFileError {
            #expect(error == .unreadable(fileName: "missing.wav"))
            #expect(error.localizedDescription.contains("can’t read"))
            #expect(!error.localizedDescription.contains("OSStatus"))
        }

        // Garbage text file -> unreadable error.
        let garbage = directory.appendingPathComponent("notes.txt")
        try Data("definitely not audio data".utf8).write(to: garbage)
        #expect(throws: AudioFileError.unreadable(fileName: "notes.txt")) {
            _ = try AudioFileStreamer.validateReadableFile(at: garbage)
        }

        // 0-byte file -> emptyAudio error.
        let zeroBytes = directory.appendingPathComponent("empty.wav")
        try Data().write(to: zeroBytes)
        #expect(throws: AudioFileError.emptyAudio(fileName: "empty.wav")) {
            _ = try AudioFileStreamer.validateReadableFile(at: zeroBytes)
        }

        // Valid WAV header with 0 audio frames -> emptyAudio error.
        let zeroFrames = try makeWAVFile(in: directory, name: "silent_empty.wav", seconds: 0)
        #expect(throws: AudioFileError.emptyAudio(fileName: "silent_empty.wav")) {
            _ = try AudioFileStreamer.validateReadableFile(at: zeroFrames)
        }

        // Valid 1.5s WAV file -> succeeds with expected duration.
        let valid = try makeWAVFile(in: directory, name: "call.wav", seconds: 1.5)
        let duration = try AudioFileStreamer.validateReadableFile(at: valid)
        #expect(abs(duration - 1.5) < 0.05)
    }

    @Test func audioFileStreamResultDetectsTruncationErrorsAndCancellation() {
        let complete = AudioFileStreamResult(
            framesRead: 160_000, expectedFrames: 160_000,
            durationRead: 10.0, expectedDuration: 10.0,
            error: nil, wasCancelled: false
        )
        #expect(!complete.isIncomplete)

        let minorCodecPadding = AudioFileStreamResult(
            framesRead: 158_000, expectedFrames: 160_000,
            durationRead: 9.875, expectedDuration: 10.0,
            error: nil, wasCancelled: false
        )
        #expect(!minorCodecPadding.isIncomplete)

        let truncated = AudioFileStreamResult(
            framesRead: 32_000, expectedFrames: 160_000,
            durationRead: 2.0, expectedDuration: 10.0,
            error: nil, wasCancelled: false
        )
        #expect(truncated.isIncomplete)

        let readFailure = AudioFileStreamResult(
            framesRead: 160_000, expectedFrames: 160_000,
            durationRead: 10.0, expectedDuration: 10.0,
            error: "Stopped reading because the file is damaged.",
            wasCancelled: false
        )
        #expect(readFailure.isIncomplete)

        let cancelled = AudioFileStreamResult(
            framesRead: 80_000, expectedFrames: 160_000,
            durationRead: 5.0, expectedDuration: 10.0,
            error: nil, wasCancelled: true
        )
        #expect(cancelled.isIncomplete)
    }

    @Test func streamerReportsCompleteAndCancelledStreamResults() async throws {
        let directory = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try makeWAVFile(in: directory, name: "valid.wav", seconds: 1.0)

        // Full read completes cleanly.
        let streamer = AudioFileStreamer()
        let result: AudioFileStreamResult = try await withCheckedThrowingContinuation { continuation in
            do {
                try streamer.start(
                    fileURL: url,
                    playAudioOutLoud: false,
                    speedMultiplier: 0,
                    onAudio: { _ in },
                    onProgress: { _, _ in },
                    onFinished: {},
                    onComplete: { continuation.resume(returning: $0) }
                )
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #expect(!result.isIncomplete)
        #expect(result.error == nil)
        #expect(!result.wasCancelled)
        #expect(result.framesRead == result.expectedFrames)

        // Stopping mid-stream reports wasCancelled + isIncomplete.
        let longURL = try makeWAVFile(in: directory, name: "long.wav", seconds: 5.0)
        let cancellingStreamer = AudioFileStreamer()
        let cancelledResult: AudioFileStreamResult = try await withCheckedThrowingContinuation { continuation in
            do {
                try cancellingStreamer.start(
                    fileURL: longURL,
                    playAudioOutLoud: false,
                    speedMultiplier: 1.0,
                    onAudio: { _ in },
                    onProgress: { _, _ in },
                    onFinished: {},
                    onComplete: { continuation.resume(returning: $0) }
                )
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(80))
                    cancellingStreamer.stop()
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #expect(cancelledResult.wasCancelled)
        #expect(cancelledResult.isIncomplete)
    }

    // MARK: - 8. Export Polish, Timecodes, Untranslated Marker & Partial/Interrupted Notices

    @Test func exportExcludesSpeakersWithoutSegmentsAndFormatsHourTimecodes() {
        let spoken = SpeakerProfile(label: "Alice", colorHex: SpeakerProfile.palette[0])
        let silent = SpeakerProfile(label: "Ghost Speaker", colorHex: SpeakerProfile.palette[1])
        var unidentified = SpeakerProfile(label: "Unidentified", colorHex: SpeakerProfile.palette[2])
        unidentified.isUnidentified = true

        let seg1 = TranscriptSegment(speakerId: spoken.id, text: "Opening remark.", startTime: 65, endTime: 70)
        let seg2 = TranscriptSegment(speakerId: spoken.id, text: "One hour in.", startTime: 3661, endTime: 3665)
        let seg3 = TranscriptSegment(speakerId: unidentified.id, text: "Background voice.", startTime: 3700, endTime: 3705)

        #expect(seg1.formattedTime == "01:05")
        #expect(seg2.formattedTime == "1:01:01")
        #expect(seg2.formattedEndTime == "1:01:05")

        let meeting = MeetingRecord(
            title: "All Hands",
            endedAt: Date(),
            durationSeconds: 3705,
            speakers: [spoken, silent, unidentified],
            segments: [seg1, seg2, seg3]
        )

        let md = meeting.exportMarkdown()
        #expect(md.contains("- **Participants:** Alice"))
        #expect(!md.contains("Ghost Speaker"))
        #expect(md.contains("**[01:05] Alice:** Opening remark."))
        #expect(md.contains("**[1:01:01] Alice:** One hour in."))
        #expect(!md.contains("- **Status:**"))
    }

    @Test func exportMarksUntranslatedLinesExceptEnglishMicrophone() {
        let remote = SpeakerProfile(label: "Carlos", colorHex: SpeakerProfile.palette[0])
        let local = SpeakerProfile(label: "You", colorHex: SpeakerProfile.localUserColorHex, isLocalUser: true)

        let translated = TranscriptSegment(
            speakerId: remote.id,
            text: "Hola equipo.",
            translatedText: "Hello team.",
            startTime: 1,
            endTime: 3,
            source: .remoteCall
        )
        let missingTranslation = TranscriptSegment(
            speakerId: remote.id,
            text: "Seguimos mañana.",
            translatedText: nil,
            startTime: 4,
            endTime: 6,
            source: .remoteCall
        )
        let englishMic = TranscriptSegment(
            speakerId: local.id,
            text: "Sounds good to me.",
            translatedText: nil,
            startTime: 7,
            endTime: 9,
            source: .localMicrophone
        )

        let meeting = MeetingRecord(
            title: "Madrid Sync",
            endedAt: Date(),
            durationSeconds: 10,
            speakers: [remote, local],
            segments: [translated, missingTranslation, englishMic],
            languageIdentifier: "es_ES",
            translationTargetLanguage: "en",
            microphoneLanguageIdentifier: "en_US"
        )

        let md = meeting.exportMarkdown(englishOnly: true)
        #expect(md.contains("**[00:01] Carlos:** Hello team."))
        #expect(!md.contains("Hello team. (untranslated)"))
        #expect(md.contains("**[00:04] Carlos:** Seguimos mañana. (untranslated)"))
        #expect(md.contains("**[00:07] You:** Sounds good to me."))
        #expect(!md.contains("Sounds good to me. (untranslated)"))

        let plain = meeting.formattedTranscriptText(englishOnly: true)
        #expect(plain.contains("[00:01] Carlos: Hello team."))
        #expect(plain.contains("[00:04] Carlos: Seguimos mañana. (untranslated)"))
        #expect(plain.contains("[00:07] You: Sounds good to me."))
        #expect(!plain.contains("Sounds good to me. (untranslated)"))
    }

    @Test func partialImportAndInterruptedNoticesAppearInMetadataAndExport() throws {
        let speaker = SpeakerProfile(label: "Host", colorHex: SpeakerProfile.palette[0])
        let seg = TranscriptSegment(speakerId: speaker.id, text: "Hello", startTime: 0, endTime: 2)

        let partial = MeetingRecord(
            title: "Podcast Import",
            endedAt: Date(),
            durationSeconds: 46,
            sourceName: "Imported: episode.m4a",
            speakers: [speaker],
            segments: [seg],
            expectedDurationSeconds: 110,
            importFailureMessage: nil
        )
        #expect(!partial.isInterrupted)
        #expect(partial.isPartialImport)
        #expect(partial.partialImportStatusText == "Imported 00:46 of 01:50")
        #expect(partial.exportMarkdown().contains("- **Status:** Imported 00:46 of 01:50"))

        let failedImport = MeetingRecord(
            title: "Damaged Import",
            endedAt: Date(),
            durationSeconds: 20,
            sourceName: "Imported: bad.wav",
            speakers: [speaker],
            segments: [seg],
            expectedDurationSeconds: 300,
            importFailureMessage: "File truncated unexpectedly."
        )
        #expect(failedImport.isPartialImport)
        #expect(failedImport.partialImportStatusText == "Stopped at 00:20 of 05:00")
        #expect(failedImport.exportMarkdown().contains("- **Status:** Stopped at 00:20 of 05:00 — File truncated unexpectedly."))

        let interrupted = MeetingRecord(
            title: "Crashed Call",
            endedAt: nil,
            durationSeconds: 90,
            speakers: [speaker],
            segments: [seg]
        )
        #expect(interrupted.isInterrupted)
        #expect(!interrupted.isPartialImport)
        #expect(interrupted.exportMarkdown().contains("- **Status:** Recording was interrupted before finishing."))

        // Verify new optional fields round-trip cleanly through JSON.
        var full = failedImport
        full.echoSweepVersion = 1
        full.microphoneLanguageIdentifier = "en_US"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let reloaded = try decoder.decode(MeetingRecord.self, from: encoder.encode(full))
        #expect(reloaded.schemaVersion == MeetingRecord.currentSchemaVersion)
        #expect(reloaded.expectedDurationSeconds == 300)
        #expect(reloaded.importFailureMessage == "File truncated unexpectedly.")
        #expect(reloaded.echoSweepVersion == 1)
        #expect(reloaded.microphoneLanguageIdentifier == "en_US")
    }
}
