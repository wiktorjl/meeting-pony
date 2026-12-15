import AVFoundation
import AppKit
import Combine
import Foundation
import SwiftUI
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
    case finalizing

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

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

    @Published var meetings: [MeetingRecord] = []
    @Published var selectedMeetingID: UUID?
    @Published var availableSources: [AudioCaptureSource] = [.allSystemAudio, .microphoneOnly]
    @Published var selectedSource: AudioCaptureSource = .allSystemAudio
    @Published var captureMicrophone: Bool = true
    @Published var micSpeakerMode: MicSpeakerMode = .recognizeMultiple
    @Published var playDemoAudioOutLoud: Bool = true
    @Published var demoSpeed: Double = 1.0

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
    private let diarizer = VoiceDiarizer()
    private let micDiarizer = VoiceDiarizer()
    private let diarizationQueue = DispatchQueue(label: "com.meetingpony.diarization", qos: .userInitiated)
    /// Mic attribution runs separately so waiting on one channel's speaker model never delays the other.
    private let micDiarizationQueue = DispatchQueue(label: "com.meetingpony.diarization.mic", qos: .userInitiated)

    private let systemTap = CoreAudioProcessTap()
    private let micCapture = MicrophoneCapture()
    private let fileStreamer = AudioFileStreamer()

    private var remoteTranscriber: LiveTranscriber?
    private var localTranscriber: LiveTranscriber?

    @Published private(set) var activeMeetingID: UUID?
    private var localSpeakerProfile: SpeakerProfile?
    private var cachedRemoteLiveSpeaker: SpeakerProfile?
    private var cachedMicLiveSpeaker: SpeakerProfile?
    private var lastRemoteSpeakerPredictAt: TimeInterval = 0
    private var lastMicSpeakerPredictAt: TimeInterval = 0

    init(store: MeetingStore = MeetingStore()) {
        self.store = store
        recognition = SpeakerRecognition(store: store.voiceProfileStore)
        errorBanner = recognition.loadError
        PerfLog.shared.startMainThreadHeartbeat()
        // Download (first run only) / compile the neural speaker-recognition model in the background
        NeuralSpeakerEmbedder.shared.loadIfNeeded()
        SpeakerActivityModelStore.shared.loadIfNeeded()
        let storeRef = store
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            storeRef.flushNow()
        }
        meetings = store.loadAll().map { record in
            var m = record
            m.coalesceSpeakerTurns()
            return m
        }
        selectedMeetingID = meetings.first?.id
        refreshSources()
    }

    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingID else { return nil }
        return meetings.first { $0.id == id }
    }

    // MARK: - Sources & Navigation

    func refreshSources() {
        let discovered = AudioSourceDiscovery.discoverSources()
        availableSources = discovered
        if !discovered.contains(selectedSource) {
            selectedSource = .allSystemAudio
        }
    }

    @discardableResult
    func deleteMeeting(id: UUID) -> MeetingRecord? {
        guard activeMeetingID != id,
              let idx = meetings.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = meetings.remove(at: idx)
        if recognition.meetingID == id { recognition.beginMeeting(nil) }
        store.delete(id: id)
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

    // MARK: - Live Conference Call Capture

    private func beginSpeakerSession(_ id: UUID) {
        recognition.beginMeeting(id)
        diarizer.reset()
        micDiarizer.reset()
        liveCaptions.items = []
        localSpeakerProfile = nil
        cachedRemoteLiveSpeaker = nil
        cachedMicLiveSpeaker = nil
        lastRemoteSpeakerPredictAt = 0
        lastMicSpeakerPredictAt = 0
    }

    func startLiveConferenceCall() {
        guard phase == .idle else { return }
        errorBanner = nil
        phase = .starting

        Task {
            do {
                let record = MeetingRecord(
                    title: Self.shortTimestamp(),
                    sourceName: selectedSource.name
                )
                meetings.insert(record, at: 0)
                selectedMeetingID = record.id
                activeMeetingID = record.id
                store.save(record)

                await prepareSpeakerModel()
                beginSpeakerSession(record.id)
                // Room / external-speaker mic acoustics are slightly softer than digital loopback
                micDiarizer.similarityThreshold = 0.855
                micDiarizer.minVoicedDurationForNewSpeaker = 1.1
                micDiarizer.labelPrefix = "Speaker"
                micDiarizer.paletteOffset = 0
                meters.demoProgress = nil

                // Start remote call tap unless user chose Microphone-Only (Room / External Speakers)
                if !selectedSource.isMicrophoneOnly {
                    let rTranscriber = LiveTranscriber()
                    self.remoteTranscriber = rTranscriber
                    try await rTranscriber.start(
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

                    let activeDiarizer = self.diarizer
                    let remoteMeter = meters.remoteAccumulator
                    let remoteActivity = self.remoteVoiceActivity
                    remoteActivity.reset()
                    try systemTap.start(source: selectedSource) { buffer, level in
                        remoteMeter.push(level)
                        if level > 0.28 { remoteActivity.markActive(at: ProcessInfo.processInfo.systemUptime) }
                        rTranscriber.appendBuffer(buffer)
                        activeDiarizer.appendAudio(buffer)
                    }
                    isRemoteTapActive = true
                }

                // Start Microphone capture (always on in Mic-Only mode, or when Mic toggle is enabled)
                if selectedSource.isMicrophoneOnly || captureMicrophone {
                    let granted = await MicrophoneCapture.requestPermission()
                    if granted {
                        let lTranscriber = LiveTranscriber()
                        self.localTranscriber = lTranscriber
                        try await lTranscriber.start(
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
                        let activeMicDiarizer = self.micDiarizer
                        let micMeter = meters.micAccumulator
                        do {
                            try micCapture.start { buffer, level in
                                micMeter.push(level)
                                lTranscriber.appendBuffer(buffer)
                                activeMicDiarizer.appendAudio(buffer)
                            }
                            isMicCaptureActive = true
                        } catch {
                            await lTranscriber.stopAndFinalize()
                            self.localTranscriber = nil
                            if selectedSource.isMicrophoneOnly {
                                throw error
                            } else {
                                errorBanner = "Microphone couldn't start (\(error.localizedDescription)); transcribing \(selectedSource.name) only."
                            }
                        }
                    } else if selectedSource.isMicrophoneOnly {
                        throw NSError(
                            domain: "MicrophoneCapture",
                            code: -3,
                            userInfo: [NSLocalizedDescriptionKey: "Microphone permission is required for Room / External Speakers mode. Grant access in System Settings → Privacy & Security → Microphone."]
                        )
                    } else {
                        errorBanner = "Microphone access wasn't granted, so only \(selectedSource.name) is being transcribed."
                    }
                }

                meters.start(wallClock: true)
                phase = .recording(.liveCall(sourceName: selectedSource.name))
            } catch {
                await cleanupCaptureHardware()
                if let failedID = activeMeetingID,
                   let idx = meetings.firstIndex(where: { $0.id == failedID }),
                   meetings[idx].segments.isEmpty {
                    meetings.remove(at: idx)
                    store.delete(id: failedID)
                    selectedMeetingID = meetings.first?.id
                }
                activeMeetingID = nil
                phase = .idle
                errorBanner = error.localizedDescription
            }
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
                let record = MeetingRecord(title: title, sourceName: sourceName)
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

                meters.start(wallClock: speedMultiplier == 1.0)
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
                            guard let self else { return }
                            self.meters.demoProgress = total > 0 ? min(1.0, elapsed / total) : 0
                            if speedMultiplier != 1.0 {
                                self.meters.elapsedSeconds = elapsed
                            }
                        }
                    },
                    onFinished: { [weak self] in
                        Task { @MainActor [weak self] in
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

    // MARK: - Stop

    func stopRecording() {
        guard case .recording = phase else { return }
        phase = .finalizing

        Task {
            await cleanupCaptureHardware()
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
                let text = try await summarizer.summarize(meeting: meeting, systemPrompt: systemPrompt) { partial in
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
                    recentQA: recentQA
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
                        self.appendOrMergeSegment(
                            speakerId: piece.speaker.id,
                            text: piece.text,
                            startTime: piece.startTime,
                            endTime: piece.endTime,
                            source: source,
                            confidence: event.confidence,
                            inMeetingAt: curIdx
                        )
                    }
                    self.recognize(samples, inMeetingAt: curIdx)
                    if let last = pieces.last { self.cachedRemoteLiveSpeaker = last.speaker }
                    self.liveCaptions.remove(id: "remote")
                    self.store.save(self.meetings[curIdx])
                }
            }
        } else {
            // Update live text IMMEDIATELY on @MainActor (<0.1ms), refresh voiceprint off-main-thread every ~0.9s
            let displaySpeaker = cachedRemoteLiveSpeaker
                ?? meetings[idx].speakers.first(where: { !$0.isLocalUser })
                ?? SpeakerProfile(label: "Speaker 1", colorHex: SpeakerProfile.palette[0])

            let caption = VolatileCaption(
                id: "remote",
                speakerId: displaySpeaker.id,
                speakerLabel: meetings[idx].speaker(for: displaySpeaker.id)?.label ?? displaySpeaker.label,
                colorHex: displaySpeaker.colorHex,
                text: event.text,
                startTime: event.startTime,
                source: source
            )
            liveCaptions.upsert(caption)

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
        PerfLog.shared.log(String(format: "UI_APPLY mic %@ hop=%.0fms words=%d", event.isFinal ? "FINAL" : "live", (PerfLog.now - event.emittedAt) * 1000, event.text.split(separator: " ").count))
        guard let meetingID = activeMeetingID,
              let idx = meetings.firstIndex(where: { $0.id == meetingID }) else { return }

        // Reject the mic hearing the call / video through the Mac's speakers: if system audio was
        // carrying voice during most of this mic speech, it's echo, not another person.
        if isMicEcho(event) || (event.isFinal && isEchoOfRecentRemoteSegment(text: event.text, in: meetings[idx])) {
            liveCaptions.remove(id: "local")
            PerfLog.shared.log("MIC_ECHO_DROPPED \(event.isFinal ? "FINAL" : "live"): \(event.text.prefix(60))")
            return
        }

        let shouldDiarizeMic = selectedSource.isMicrophoneOnly || micSpeakerMode == .recognizeMultiple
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
                            self.appendOrMergeSegment(
                                speakerId: speaker.id,
                                text: piece.text,
                                startTime: piece.startTime,
                                endTime: piece.endTime,
                                source: .localMicrophone,
                                confidence: event.confidence,
                                inMeetingAt: curIdx
                            )
                        }
                        self.recognize(samples, inMeetingAt: curIdx)
                        self.liveCaptions.remove(id: "local")
                        self.store.save(self.meetings[curIdx])
                    }
                }
            } else {
                // Render live words IMMEDIATELY (<0.1ms) without waiting on FFT/pitch DSP
                let displaySpeaker = cachedMicLiveSpeaker
                    ?? meetings[idx].speakers.last
                    ?? SpeakerProfile(label: hasRemoteSpeech ? "You (Mic)" : "Speaker 1", colorHex: SpeakerProfile.palette[0])

                let caption = VolatileCaption(
                    id: "local",
                    speakerId: displaySpeaker.id,
                    speakerLabel: meetings[idx].speaker(for: displaySpeaker.id)?.label ?? displaySpeaker.label,
                    colorHex: displaySpeaker.colorHex,
                    text: event.text,
                    startTime: event.startTime,
                    source: .localMicrophone
                )
                liveCaptions.upsert(caption)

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
            appendOrMergeSegment(
                speakerId: youProfile.id,
                text: event.text,
                startTime: event.startTime,
                endTime: event.endTime,
                source: .localMicrophone,
                confidence: event.confidence,
                inMeetingAt: idx
            )
            if let spIdx = meetings[idx].speakers.firstIndex(where: { $0.id == youProfile.id }) {
                meetings[idx].speakers[spIdx].segmentCount += 1
                meetings[idx].speakers[spIdx].totalSpeakingSeconds += max(0.3, event.endTime - event.startTime)
            }
            liveCaptions.remove(id: "local")
            store.save(meetings[idx])
        } else {
            let caption = VolatileCaption(
                id: "local",
                speakerId: youProfile.id,
                speakerLabel: meetings[idx].speaker(for: youProfile.id)?.label ?? "You",
                colorHex: youProfile.colorHex,
                text: event.text,
                startTime: event.startTime,
                source: .localMicrophone
            )
            liveCaptions.upsert(caption)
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
            // Preserve any custom label the user assigned
            let existingLabel = meetings[idx].speakers[existingIdx].label
            var updated = speaker
            updated.label = existingLabel
            if meetings[idx].speakers[existingIdx] != updated {
                meetings[idx].speakers[existingIdx] = updated
            }
        } else {
            meetings[idx].speakers.append(speaker)
        }
    }

    private func appendOrMergeSegment(
        speakerId: UUID,
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        source: AudioChannelSource,
        confidence: Double?,
        inMeetingAt idx: Int
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // One bubble per speaker turn: keep appending while the same person (on the same channel) talks
        if var last = meetings[idx].segments.last,
           last.speakerId == speakerId,
           last.source == source {
            let joiner = last.text.hasSuffix(" ") ? "" : " "
            last.text += joiner + trimmed
            last.endTime = max(last.endTime, endTime)
            meetings[idx].segments[meetings[idx].segments.count - 1] = last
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
        }

        meetings[idx].durationSeconds = max(meetings[idx].durationSeconds, endTime)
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
                    _ = try recognition.rememberPending(speakerID)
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

    func renameProfile(_ id: UUID, to name: String) throws { try recognition.rename(id, to: name) }
    func mergeProfile(_ id: UUID, into target: UUID) throws { try recognition.merge(id, into: target) }
    func forgetProfile(_ id: UUID) throws { try recognition.forget(id) }

    private func applySpeakerLabel(meetingID: UUID, speakerID: UUID, newLabel: String) {
        let cleaned = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
              let sIdx = meetings[mIdx].speakers.firstIndex(where: { $0.id == speakerID }) else { return }

        meetings[mIdx].speakers[sIdx].label = cleaned

        if activeMeetingID == meetingID {
            diarizer.renameSpeaker(id: speakerID, newLabel: cleaned)
            micDiarizer.renameSpeaker(id: speakerID, newLabel: cleaned)
            for c in liveCaptions.items where c.speakerId == speakerID {
                liveCaptions.update(id: c.id) { $0.speakerLabel = cleaned }
            }
        }

        store.save(meetings[mIdx])
    }

    func reassignSegment(meetingID: UUID, segmentID: UUID, newSpeakerID: UUID) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
              let segIdx = meetings[mIdx].segments.firstIndex(where: { $0.id == segmentID }) else { return }

        meetings[mIdx].segments[segIdx].speakerId = newSpeakerID
        meetings[mIdx].coalesceSpeakerTurns()
        recomputeSpeakerStats(inMeetingAt: mIdx)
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
        let md = meeting.exportMarkdown()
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
                try meeting.exportMarkdown().write(to: url, atomically: true, encoding: .utf8)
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
        isRemoteTapActive = false
        isMicCaptureActive = false
        systemTap.stop()
        micCapture.stop()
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
