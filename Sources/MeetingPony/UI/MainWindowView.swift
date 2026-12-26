import AppKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

enum DeckDetailTab: String, CaseIterable, Identifiable {
    case transcript
    case summary
    case ask
    case notes

    var id: String { rawValue }

    var label: String {
        switch self {
        case .transcript: return "TRANSCRIPT"
        case .summary: return "SUMMARY"
        case .ask: return "ASK"
        case .notes: return "NOTES"
        }
    }
}

private struct TranscriptRemoval {
    let ids: Set<UUID>
    let section: String?
    let filtered: Bool

    var title: String {
        if let section {
            return "Remove \(filtered ? "matches" : "transcripts") from “\(section)”?"
        }
        return filtered ? "Remove all matching transcripts?" : "Remove all saved transcripts?"
    }
}

struct MainWindowView: View {
    @ObservedObject var controller: MeetingController
    @AppStorage("deckCompactMode") private var isCompactMode = false
    @AppStorage("deckFloatOnTop") private var floatOnTop = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var detailTab: DeckDetailTab = .transcript
    /// Too narrow for every label in the full deck's top row, so its lamps, counts and PIN/MINI text are dropped.
    @State private var isNarrowDeck = false
    @State private var showVoices = false

    init(controller: MeetingController, initialTab: DeckDetailTab = .transcript, initialShowVoices: Bool = false) {
        self.controller = controller
        _detailTab = State(initialValue: initialTab)
        _showVoices = State(initialValue: initialShowVoices)
    }
    @State private var showVocabulary = false
    @State private var selectedProfileID: UUID?
    @State private var speakerSearch = ""
    @State private var historySearch = ""
    @State private var transcriptTarget: UUID?
    @State private var searchText = ""
    @State private var selectedTag: String? = nil
    @State private var cachedFilteredIDs: [UUID]? = nil
    @State private var appliedQuery = ""
    @State private var searchDebounceTask: Task<Void, Never>? = nil
    @State private var renamingMeetingID: UUID?
    @State private var titleDraft = ""
    @State private var taggingMeetingID: UUID?
    @State private var tagDraft = ""
    @State private var archiveDate = Date.now
    @State private var pendingRemoval: TranscriptRemoval?
    @State private var recentlyDeleted: (meetings: [MeetingRecord], selection: UUID?)?
    @State private var pendingUndoToast: ToastMessage?
    @State private var undoExpireTask: Task<Void, Never>?
    @State private var toast: ToastMessage?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var voiceResetError: String?
    @State private var isFileDropTargeted = false

    // Mini-mode inline Quick Ask state
    @State private var miniQuestionDraft = ""
    @State private var showMiniAnswerCard = false

    /// The field a menu command wants to type in. The field clears it once it has focus.
    @State private var focus: DeckFocus?
    @State private var askAllCalls = false
    /// Unsent notes, kept while you look at another tab or meeting.
    @State private var noteDrafts: [UUID: NoteDraft] = [:]
    @State private var noteTarget: UUID?

    private var selectedMeeting: MeetingRecord? { controller.selectedMeeting }

    private var selectedIsLive: Bool {
        selectedMeeting != nil && selectedMeeting?.id == controller.activeMeetingID
    }

    private var transcriptQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasTranscriptFilter: Bool { selectedTag != nil || !transcriptQuery.isEmpty }
    // During the debounce the rows still belong to the previous query. Never
    // let a "Remove Matches" confirmation capture those stale IDs.
    private var searchPending: Bool { appliedQuery != transcriptQuery }

    private var filteredMeetings: [MeetingRecord] {
        guard hasTranscriptFilter else { return controller.meetings }
        if let ids = cachedFilteredIDs {
            let byID = Dictionary(uniqueKeysWithValues: controller.meetings.map { ($0.id, $0) })
            return ids.compactMap { byID[$0] }
        }
        return computeFilteredMeetings()
    }

    private func computeFilteredMeetings() -> [MeetingRecord] {
        let query = transcriptQuery
        let strippedQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query
        return controller.meetings.filter { meeting in
            if let tag = selectedTag,
               !meeting.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                return false
            }
            guard !query.isEmpty else { return true }
            if meeting.title.localizedCaseInsensitiveContains(query) { return true }
            if meeting.sourceName.localizedCaseInsensitiveContains(query) { return true }
            if !strippedQuery.isEmpty,
               meeting.tags.contains(where: { $0.localizedCaseInsensitiveContains(strippedQuery) }) {
                return true
            }
            if meeting.speakers.contains(where: { $0.label.localizedCaseInsensitiveContains(query) }) { return true }
            if meeting.segments.contains(where: { $0.matchesSearch(query) }) { return true }
            if let summary = meeting.summary?.text, summary.localizedCaseInsensitiveContains(query) { return true }
            if meeting.userNotes.contains(where: { $0.text.localizedStandardContains(query) }) { return true }
            return false
        }
    }

    private func updateFilteredMeetingsCache(debounced: Bool) {
        searchDebounceTask?.cancel()
        searchDebounceTask = nil

        guard hasTranscriptFilter else {
            cachedFilteredIDs = nil
            appliedQuery = ""
            return
        }

        if debounced {
            searchDebounceTask = Task {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    cachedFilteredIDs = computeFilteredMeetings().map(\.id)
                    appliedQuery = transcriptQuery
                }
            }
        } else {
            cachedFilteredIDs = computeFilteredMeetings().map(\.id)
            appliedQuery = transcriptQuery
        }
    }

    private var sidebarSearchBinding: Binding<String> {
        Binding(
            get: { searchText },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && cachedFilteredIDs == nil {
                    // Snapshot current order before body re-evaluates so fast typing
                    // never triggers synchronous full-archive scans during debounce.
                    cachedFilteredIDs = controller.meetings.map(\.id)
                }
                searchText = newValue
            }
        )
    }

    private var unreadableMeetingsMessage: String? {
        let count = controller.unreadableMeetingFiles.count
        if let dirError = controller.storeDirectoryError {
            if count > 0 {
                return "\(dirError) \(count) recording\(count == 1 ? "" : "s") couldn’t be opened."
            }
            return dirError
        }
        guard count > 0 else { return nil }
        return "\(count) recording\(count == 1 ? "" : "s") couldn’t be opened."
    }

    private var isDualInputLiveSession: Bool {
        switch controller.phase {
        case .recording(.liveCall), .paused(.liveCall):
            return controller.activeCaptureMode.capturesSystemAudio
                && controller.activeCaptureMode.capturesMicrophone
        default:
            return false
        }
    }

    private func animateIfAllowed(_ animation: Animation?, _ body: () -> Void) {
        if reduceMotion {
            body()
        } else {
            withAnimation(animation, body)
        }
    }

    private var visibleProfiles: [RememberedSpeaker] {
        let term = speakerSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return controller.recognition.profiles
            .filter { term.isEmpty || $0.name.localizedStandardContains(term) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            AppTheme.windowBackdrop
                .ignoresSafeArea()

            if isCompactMode {
                compactCallStack
                    .padding(5)
            } else {
                expandedReviewDeck
                    .padding(4)
            }

            if let toast {
                ToastPill(
                    toast: toast,
                    onAction: toast.actionTitle != nil ? { undoLastDelete() } : nil
                )
                .padding(.bottom, isCompactMode ? 52 : 16)
                .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
                .zIndex(20)
            }

            if isFileDropTargeted {
                FileDropOverlay(isBusy: controller.phase.isBusy)
                    .transition(.opacity)
                    .zIndex(30)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isFileDropTargeted, perform: importDroppedFiles)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isFileDropTargeted)
        .navigationTitle(nativeWindowTitle)
        .background(DeckWindowAccessor(isCompactMode: isCompactMode, floatOnTop: floatOnTop, title: nativeWindowTitle))
        .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.86), value: toast)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.errorBanner != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.interruptionBanner != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.saveErrorBanner != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: unreadableMeetingsMessage != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: controller.translationPackNotice != nil)
        .translationTask(controller.translationDownloadConfig) { session in
            await controller.handleTranslationTaskSession(session)
        }
        .onChange(of: controller.selectedLanguageIdentifier) { _, _ in controller.prepareTranscriptionModel() }
        .onChange(of: controller.micUsesEnglish) { _, _ in controller.prepareTranscriptionModel() }
        .onChange(of: searchText) { _, newValue in
            let isCleared = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            updateFilteredMeetingsCache(debounced: !isCleared)
        }
        .onChange(of: selectedTag) { _, _ in
            updateFilteredMeetingsCache(debounced: false)
        }
        .onChange(of: controller.searchContentVersion) { _, _ in
            updateFilteredMeetingsCache(debounced: false)
        }
        .onDisappear {
            searchDebounceTask?.cancel()
            toastDismissTask?.cancel()
            undoExpireTask?.cancel()
        }
        .onReceive(controller.deckCommands, perform: perform)
        .sheet(isPresented: $showVocabulary) { VocabularyView(controller: controller) }
        .task(id: selectedMeeting?.id) {
            if let id = selectedMeeting?.id { controller.refreshNotes(for: id) }
        }
        .onChange(of: controller.activeMeetingID) { _, id in
            if id != nil {
                showVoices = false
                detailTab = .transcript
            }
        }
        .onChange(of: selectedMeeting?.id) { _, _ in
            showMiniAnswerCard = false
            miniQuestionDraft = ""
        }
        .onChange(of: controller.allTags) { _, tags in
            if let active = selectedTag,
               !tags.contains(where: { $0.caseInsensitiveCompare(active) == .orderedSame }) {
                selectedTag = nil
            }
        }
        .alert("Rename Recording", isPresented: Binding(
            get: { renamingMeetingID != nil },
            set: { if !$0 { renamingMeetingID = nil } }
        )) {
            TextField("Title", text: $titleDraft)
            Button("Rename") {
                if let id = renamingMeetingID {
                    controller.updateMeetingTitle(meetingID: id, newTitle: titleDraft)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Add Tag", isPresented: Binding(
            get: { taggingMeetingID != nil },
            set: { if !$0 { taggingMeetingID = nil } }
        )) {
            TextField("e.g. standup, design, q4", text: $tagDraft)
            Button("Add") {
                if let id = taggingMeetingID {
                    controller.addTags(from: tagDraft, to: id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Separate multiple tags with commas.")
        }
    }

    // MARK: - Importing files

    /// Refusing the drop while busy sends the file back to where it was dragged from.
    private func importDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard !controller.phase.isBusy else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            controller.importDroppedFiles(urls)
        }
        return true
    }

    private func importButton(height: CGFloat, fontSize: CGFloat) -> some View {
        Button {
            controller.importAudioFile()
        } label: {
            Text("IMPORT")
                .font(AppTheme.monoLabel(fontSize, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(AppTheme.ink)
                .padding(.horizontal, 6)
                .frame(height: height)
        }
        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
        .fixedSize()
        .disabled(controller.phase.isBusy)
        .help("Transcribe an audio or video file (⌘O), or drop one on this window")
        .accessibilityLabel("Import audio file")
    }

    // MARK: - MODE A: COMPACT CALL MODE (3-Module Winamp Stack)

    private var compactCallStack: some View {
        VStack(spacing: 5) {
            // MODULE 1: Head Deck (Recessed CRT LCD + Transport Keys)
            DeckModule(cornerRadius: 4.5) {
                VStack(spacing: 0) {
                    CompactHeadOLED(
                        controller: controller,
                        meters: controller.meters,
                        meeting: selectedMeeting,
                        isLive: selectedIsLive
                    )
                    .padding(.horizontal, 7)
                    .padding(.top, 7)
                    .padding(.bottom, 6)

                    compactTransportStrip
                        .padding(.horizontal, 7)
                        .padding(.bottom, 7)
                }
            }

            // MODULE 2: Live Transcript Stream
            DeckModule(cornerRadius: 4.5) {
                VStack(spacing: 0) {
                    DeckModuleHeader(
                        title: compactStreamTitle,
                        height: 24,
                        active: selectedIsLive && controller.phase.isRecording
                    ) {
                        EmptyView()
                    } trailing: {
                        HStack(spacing: 5) {
                            // With nothing selected, CompactReadyView has its own import button.
                            if selectedMeeting != nil && !controller.phase.isBusy {
                                importButton(height: 16, fontSize: 8)
                            }
                            if selectedMeeting != nil {
                                compactTabButton(.summary, hint: "⌘2")
                                compactTabButton(.notes, hint: "⌘4")
                            }
                            if selectedIsLive && controller.phase == .finalizing {
                                WinampTelemetryBadge(text: "SAVING…", tint: AppTheme.inkSecondary)
                            } else if selectedIsLive && controller.phase == .starting {
                                WinampTelemetryBadge(text: "STARTING…", tint: AppTheme.ledAmber)
                            } else if selectedIsLive && controller.phase.isRecording {
                                WinampTelemetryBadge(text: "LIVE", tint: AppTheme.ledMint)
                            } else if selectedIsLive && controller.phase.isPaused {
                                WinampTelemetryBadge(text: "PAUSED", tint: AppTheme.ledAmber)
                            } else if let meeting = selectedMeeting {
                                WinampTelemetryBadge(
                                    text: meeting.durationSeconds > 0 ? meeting.formattedDuration : "READY",
                                    tint: AppTheme.oledDim,
                                    isLit: false
                                )
                            }

                            if selectedMeeting != nil {
                                Menu {
                                    ForEach(controller.meetings.prefix(12)) { m in
                                        Button {
                                            controller.selectedMeetingID = m.id
                                        } label: {
                                            if m.id == controller.selectedMeetingID {
                                                Label(m.title, systemImage: "checkmark")
                                            } else {
                                                Text(m.title)
                                            }
                                        }
                                    }
                                    Divider()
                                    Button("Expand Full Archive…") {
                                        isCompactMode = false
                                    }
                                } label: {
                                    Image(systemName: "list.bullet")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(AppTheme.inkSecondary)
                                        .frame(width: 19, height: 16)
                                }
                                .menuStyle(.button)
                                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                                .menuIndicator(.hidden)
                                .help("Switch recording")
                            }
                        }
                    }

                    alertBanners(compact: true)

                    if let meeting = selectedMeeting {
                        meetingDetailStatusBar(for: meeting, compact: true)

                        replayBar(for: meeting, compact: true)

                        if detailTab == .summary {
                            summary(for: meeting)
                        } else if detailTab == .notes {
                            notes(for: meeting, compact: true)
                        } else {
                            TranscriptView(
                                controller: controller,
                                meeting: meeting,
                                isLive: selectedIsLive,
                                isCompact: true,
                                targetSegmentID: $transcriptTarget,
                                onBrowseSpeaker: { id in
                                    isCompactMode = false
                                    browseSpeaker(id)
                                },
                                searchQuery: "",
                                activeTagFilter: nil,
                                onSelectTag: { _ in },
                                onToast: { icon, text in showToast(icon: icon, text: text) }
                            )
                        }
                    } else {
                        CompactReadyView(
                            scope: controller.captureScopeDescription,
                            isBusy: controller.phase.isBusy,
                            onRecord: { controller.startLiveConferenceCall() },
                            onImport: { controller.importAudioFile() },
                            onDemo: { controller.startLiveDemoCall() }
                        )
                    }
                }
            }
            .frame(maxHeight: .infinity)

            // MODULE 3: Quick Ask Strip (with collapsible live answer card)
            if let meeting = selectedMeeting {
                DeckModule(cornerRadius: 4.5) {
                    CompactQuickAskModule(
                        controller: controller,
                        qaJob: controller.qaJob,
                        onJump: { openTurn(meetingID: meeting.id, segmentID: $0) },
                        meeting: meeting,
                        isLive: selectedIsLive && controller.phase.isRecording,
                        questionDraft: $miniQuestionDraft,
                        focus: $focus,
                        showAnswerCard: $showMiniAnswerCard,
                        onExpandToAsk: {
                            detailTab = .ask
                            isCompactMode = false
                        },
                        onToast: { icon, text in showToast(icon: icon, text: text) }
                    )
                }
            }
        }
    }

    /// Shows a tab in the compact deck, or returns to the transcript when it is already showing.
    private func compactTabButton(_ tab: DeckDetailTab, hint: String) -> some View {
        let isActive = detailTab == tab
        return Button {
            animateIfAllowed(.easeOut(duration: 0.12)) { detailTab = isActive ? .transcript : tab }
        } label: {
            Text(tab.label)
                .font(AppTheme.monoLabel(8, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(isActive ? AppTheme.activeHighlight : AppTheme.ledBlue)
                .padding(.horizontal, 5.5)
                .frame(height: 16)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isActive ? .active : .standard, cornerRadius: 2.5))
        .fixedSize()
        .help(isActive ? "Show transcript (⌘1)" : "Show \(tab.label.lowercased()) (\(hint))")
        .accessibilityLabel(isActive ? "Show transcript" : "Show \(tab.label.lowercased())")
    }

    private var compactStreamTitle: String {
        if detailTab == .notes && selectedMeeting != nil { return "MY NOTES" }
        if detailTab == .summary && selectedMeeting != nil { return selectedIsLive && controller.phase.canStop ? "LIVE SUMMARY" : "SUMMARY" }
        if selectedIsLive && controller.phase.canStop { return "LIVE TRANSCRIPT" }
        if let meeting = selectedMeeting {
            return meeting.title.uppercased()
        }
        return "READY"
    }

    @ViewBuilder
    private var compactTransportStrip: some View {
        HStack(spacing: 4) {
            switch controller.phase {
            case .recording, .paused:
                let paused = controller.phase.isPaused
                Button {
                    controller.stopRecording()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("STOP")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .fixedSize()
                .help("Stop recording (⌘R)")

                Button {
                    controller.togglePause()
                } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.ink)
                        .frame(width: 26, height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .fixedSize()
                .help(paused ? "Resume recording (⇧⌘P)" : "Pause recording (⇧⌘P)")

                Spacer(minLength: 3)

                HStack(spacing: 4) {
                    HardwareLED(color: paused ? AppTheme.ledAmber : AppTheme.ledMint, isOn: true, size: 4.5)
                    Text(controller.phase == .recording(.liveCall) || controller.phase == .paused(.liveCall)
                         ? controller.activeCaptureMode.shortLabel : "FILE")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.ledMint)
                        .lineLimit(1)
                }
                .padding(.horizontal, 6.5)
                .frame(height: 25)
                .recessedWell(cornerRadius: 3)
                .fixedSize()

            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("STARTING…")
                        .font(AppTheme.monoLabel(9, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                Spacer(minLength: 3)
                if controller.canCancelStart {
                    Button {
                        controller.cancelStart()
                    } label: {
                        Text("CANCEL")
                            .font(AppTheme.monoLabel(9, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 25)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .fixedSize()
                }

            case .finalizing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("SAVING…")
                        .font(AppTheme.monoLabel(9, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                Spacer(minLength: 3)

            case .idle:
                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    HStack(spacing: 4.5) {
                        Circle().fill(.white).frame(width: 5.5, height: 5.5)
                        Text("REC")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .fixedSize()
                .help(controller.captureMode.recordHelpText)

                captureModeMenu(height: 25)
                languageMenu
                Spacer(minLength: 3)
            }

            deckPinButton(height: 25)
            deckModeToggleButton(isCompact: true, height: 25)
        }
    }

    // MARK: - MODE B: EXPANDED REVIEW MODE (Cohesive 2-Pane Winamp Rack Deck)

    private var expandedReviewDeck: some View {
        let history = showVoices ? controller.speakerHistory : nil
        let profiles = showVoices ? visibleProfiles : []
        let profile = profiles.first { $0.id == selectedProfileID } ?? profiles.first

        return DeckModule(cornerRadius: 5) {
            VStack(spacing: 0) {
                expandedControlDeck

                EtchedSeam(axis: .horizontal)

                // Clean 2-Pane Body (Left Winamp Playlist/Voices Rail + Right Main Deck)
                HStack(spacing: 0) {
                    leftRail(history: history, profiles: profiles)
                        .frame(width: 240)

                    EtchedSeam(axis: .vertical)

                    rightWorkspace(history: history, profile: profile)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onChange(of: profile?.id) { _, id in
            guard let id, id != selectedProfileID else { return }
            selectedProfileID = id
        }
        .onChange(of: selectedProfileID) { _, _ in historySearch = "" }
    }

    private var nativeWindowTitle: String {
        if isCompactMode {
            return "Meeting Pony"
        }
        if showVoices { return "Meeting Pony — Saved Voices" }
        if let meeting = selectedMeeting {
            let dur = meeting.durationSeconds > 0 ? " · \(meeting.formattedDuration)" : ""
            return "\(meeting.title)\(dur)"
        }
        return "Meeting Pony"
    }

    private var expandedControlDeck: some View {
        HStack(spacing: 8) {
            // Left: Hardware Transport Keys
            switch controller.phase {
            case .recording, .paused:
                let paused = controller.phase.isPaused
                Button {
                    controller.stopRecording()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("STOP")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .fixedSize()
                .help("Stop recording (⌘R)")

                Button {
                    controller.togglePause()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text(paused ? "RESUME" : "PAUSE")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.4)
                    }
                    .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.ink)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .fixedSize()
                .help(paused ? "Resume recording (⇧⌘P)" : "Pause recording (⇧⌘P)")

            case .starting:
                if controller.canCancelStart {
                    Button {
                        controller.cancelStart()
                    } label: {
                        Text("CANCEL")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .help("Cancel before recording starts (⌘R)")
                }

            case .finalizing:
                EmptyView()

            case .idle:
                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(.white).frame(width: 6, height: 6)
                        Text("REC")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .fixedSize()
                .help(controller.captureMode.recordHelpText)

                captureModeMenu(height: 28)
                languageMenu
            }

            // Center-Left: Always-present Recessed Winamp Status LCD Deck
            ExpandedDeckOLED(
                controller: controller,
                meters: controller.meters,
                meeting: selectedMeeting,
                isDualInput: isDualInputLiveSession
            )

            Spacer(minLength: 4)

            // Right: Mode Rack Switches + Export + Window Utility Keys (Pin & Mini)
            if !showVoices, let meeting = selectedMeeting {
                HStack(spacing: 4) {
                    modeSwitchButton(.transcript, badge: nil, hint: "⌘1")
                    modeSwitchButton(.summary, badge: nil, hint: "⌘2")
                    modeSwitchButton(.ask, badge: meeting.qaHistory.isEmpty ? nil : "\(meeting.qaHistory.count)", hint: "⌘3")
                    modeSwitchButton(.notes, badge: meeting.userNotes.isEmpty ? nil : "\(meeting.userNotes.count)", hint: "⌘4")
                }

                exportMenu(for: meeting)

                EtchedSeam(axis: .vertical)
                    .frame(height: 18)
            }

            HStack(spacing: 4) {
                deckPinButton(height: 28)
                deckModeToggleButton(isCompact: false, height: 28)
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width < 940 } action: { isNarrowDeck = $0 }
        .background(
            LinearGradient(
                colors: [AppTheme.controlDeckTop, AppTheme.controlDeckBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func deckPinButton(height: CGFloat) -> some View {
        Button {
            floatOnTop.toggle()
        } label: {
            HStack(spacing: 3.5) {
                HardwareLED(color: AppTheme.signalOrange, isOn: floatOnTop, size: 4.5)
                Image(systemName: floatOnTop ? "pin.fill" : "pin")
                    .font(.system(size: 8.5, weight: .bold))
                if isCompactMode || !isNarrowDeck {
                    Text("PIN")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.6)
                }
            }
            .foregroundStyle(floatOnTop ? AppTheme.activeHighlight : AppTheme.inkSecondary)
            .padding(.horizontal, 7)
            .frame(height: height)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: floatOnTop ? .active : .standard))
        .fixedSize()
        .help(floatOnTop ? "Unpin window from floating above other apps" : "Pin window to float above other apps")
        .accessibilityLabel(floatOnTop ? "Unpin window from floating on top" : "Float window on top")
    }

    private func deckModeToggleButton(isCompact: Bool, height: CGFloat) -> some View {
        Button {
            animateIfAllowed(.easeOut(duration: 0.15)) {
                isCompactMode.toggle()
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: isCompact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 8, weight: .bold))
                if isCompact || !isNarrowDeck {
                    Text(isCompact ? "FULL" : "MINI")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.6)
                }
            }
            .foregroundStyle(AppTheme.activeHighlight)
            .padding(.horizontal, 7)
            .frame(height: height)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: .active))
        .fixedSize()
        .help(isCompact ? "Expand to full review mode (⇧⌘M)" : "Switch to compact call deck (⇧⌘M)")
        .accessibilityLabel(isCompact ? "Full deck" : "Mini deck")
    }

    private func modeSwitchButton(_ tab: DeckDetailTab, badge: String?, hint: String) -> some View {
        let isActive = detailTab == tab
        return Button {
            animateIfAllowed(.easeOut(duration: 0.14)) {
                detailTab = tab
            }
        } label: {
            HStack(spacing: 5) {
                if !isNarrowDeck { HardwareLED(color: AppTheme.signalOrange, isOn: isActive, size: 4) }
                Text(tab.label)
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .tracking(0.6)
                if let badge, !isNarrowDeck {
                    Text(badge)
                        .font(AppTheme.monoLabel(8, weight: .bold))
                        .foregroundStyle(isActive ? AppTheme.signalOrange : AppTheme.inkTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            isActive ? AppTheme.signalOrange.opacity(0.2) : AppTheme.wellFill,
                            in: RoundedRectangle(cornerRadius: 2)
                        )
                }
            }
            .foregroundStyle(isActive ? AppTheme.activeHighlight : AppTheme.inkSecondary)
            .padding(.horizontal, 8.5)
            .frame(height: 28)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isActive ? .active : .standard))
        .lineLimit(1)
        .fixedSize()
        .help("\(tab.label.capitalized) (\(hint))")
    }

    // MARK: - Left Archive & Voices Rail (Expanded Mode — Winamp Playlist Aesthetic)

    private func leftRail(history: SpeakerHistory?, profiles: [RememberedSpeaker]) -> some View {
        VStack(spacing: 0) {
            // Aligned 34px Sub-Toolbar: TRANSCRIPTS | VOICES Hardware Rocker + Import Keycap
            DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 8) {
                HardwareRockerSwitch(
                    selection: $showVoices,
                    options: [
                        .init(value: false, label: "TRACKS"),
                        .init(value: true, label: "VOICES")
                    ],
                    compact: true
                )

                importButton(height: 22, fontSize: 8.5)
            }

            if let history {
                SpeakerDirectory(
                    profiles: profiles,
                    history: history,
                    search: $speakerSearch,
                    selection: $selectedProfileID
                )
            } else {
                transcriptsSidebar
            }
        }
        .background(AppTheme.surfaceRail)
    }

    private var activeSectionTitle: String? {
        switch controller.phase {
        case .starting: return "Starting"
        case .recording: return "Live Now"
        case .paused: return "Paused"
        case .finalizing: return "Saving"
        case .idle: return nil
        }
    }

    private func rowActivity(for meeting: MeetingRecord) -> MeetingRow.Activity {
        guard meeting.id == controller.activeMeetingID else { return .saved }
        switch controller.phase {
        case .starting: return .starting
        case .recording: return .recording
        case .paused: return .paused
        case .finalizing: return .saving
        case .idle: return .saved
        }
    }

    private var transcriptsSidebar: some View {
        let visible = filteredMeetings
        let sections = MeetingDateSection.group(visible, activeID: controller.activeMeetingID,
                                                paused: controller.phase.isPaused,
                                                activeTitle: activeSectionTitle,
                                                now: archiveDate)
        let trackNumbers = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($0.element.id, $0.offset + 1) })
        let totalRuntime = visible.reduce(0.0) { $0 + max(0, $1.durationSeconds) }
        return VStack(spacing: 0) {
            if !controller.meetings.isEmpty {
                SidebarSearchField(text: sidebarSearchBinding, prompt: "Search transcripts…", focus: $focus)
                    .padding(.horizontal, 8)
                    .padding(.top, 7)
                    .padding(.bottom, 6)

                if !controller.allTags.isEmpty {
                    SidebarTagFilterBar(tags: controller.allTags, selectedTag: $selectedTag)
                        .padding(.bottom, 6)
                }
            }

            // Winamp Playlist (PL) recessed CRT-black track well
            Group {
                if controller.meetings.isEmpty {
                    if controller.isLoadingArchive {
                        VStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("LOADING TRANSCRIPTS…")
                                .font(AppTheme.monoLabel(9, weight: .bold))
                                .tracking(0.9)
                                .foregroundStyle(AppTheme.inkTertiary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 6) {
                            HardwareLED(color: AppTheme.ledMint, isOn: true, size: 5)
                            Text("PLAYLIST EMPTY")
                                .font(AppTheme.monoLabel(9.5, weight: .bold))
                                .tracking(0.9)
                                .foregroundStyle(AppTheme.inkTertiary)
                            Text("Press REC, or import an audio file.")
                                .font(.caption)
                                .foregroundStyle(AppTheme.inkSecondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 14)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else if visible.isEmpty {
                    VStack(spacing: 8) {
                        Text("NO MATCHES")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(AppTheme.inkTertiary)
                        Button {
                            searchText = ""
                            selectedTag = nil
                        } label: {
                            Text("CLEAR FILTER")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.ink)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(HardwareKeyButtonStyle())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(sections) { section in
                                transcriptSectionHeader(section)

                                ForEach(section.meetings) { meeting in
                                    let activity = rowActivity(for: meeting)
                                    MeetingRow(
                                        trackNumber: trackNumbers[meeting.id] ?? 1,
                                        meeting: meeting,
                                        activity: activity,
                                        isActive: meeting.id == controller.activeMeetingID,
                                        isSelected: meeting.id == controller.selectedMeetingID,
                                        onSelect: {
                                            controller.selectedMeetingID = meeting.id
                                        },
                                        onDelete: (activity != .saved || searchPending) ? nil : { removeTranscripts([meeting.id]) }
                                    )
                                    .contextMenu { contextMenu(for: meeting) }
                                    // Rebuild a row that moves between sections. The lazy stack otherwise
                                    // reuses the old one, which kept saying “Saving” after a recording ended.
                                    .id("\(section.id.rawValue)-\(meeting.id)")
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .recessedWell(cornerRadius: 3, fill: AppTheme.playlistWell)
            .padding(.horizontal, 7)
            .padding(.top, controller.meetings.isEmpty ? 7 : 0)
            .padding(.bottom, 7)

            transcriptFooter(count: visible.count, totalRuntime: totalRuntime, sections: sections)
        }
        .onAppear { archiveDate = .now }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in archiveDate = .now }
        .alert(pendingRemoval?.title ?? "Remove transcripts?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { removal in
            Button("Remove", role: .destructive) { removeTranscripts(removal.ids) }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            let count = removal.ids.count
            Text("This deletes \(count) \(count == 1 ? "transcript" : "transcripts") and associated notes, summaries, Q&A and saved audio from this Mac. Active recordings and saved voice profiles are kept.")
        }
    }

    private func transcriptSectionHeader(_ section: MeetingDateSection) -> some View {
        HStack(spacing: 5) {
            Text(section.title.uppercased())
                .font(AppTheme.monoLabel(8, weight: .bold))
                .tracking(1.0)
                .foregroundStyle(section.id == .active ? AppTheme.ledMint : AppTheme.inkTertiary)

            Rectangle()
                .fill(AppTheme.hairlineSoft)
                .frame(height: 1)

            if section.id == .active {
                if controller.phase.canStop {
                    WinampTelemetryBadge(text: controller.transcriptionEngineLabel.uppercased(), tint: AppTheme.ledMint)
                }
            } else {
                Button {
                    pendingRemoval = TranscriptRemoval(ids: Set(section.meetings.map(\.id)),
                                                       section: section.title, filtered: hasTranscriptFilter)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(AppTheme.inkTertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(searchPending)
                .accessibilityLabel("Remove \(hasTranscriptFilter ? "matching " : "")transcripts from \(section.title)")
                .help("Remove \(hasTranscriptFilter ? "matching " : "")transcripts from \(section.title)…")
            }
        }
        .frame(minHeight: 20)
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.top, 5)
    }

    private func transcriptFooter(count: Int, totalRuntime: TimeInterval, sections: [MeetingDateSection]) -> some View {
        let saved = sections.filter { $0.id != .active }
        let countText: String = {
            if searchPending {
                return "SEARCHING…"
            }
            if controller.meetings.isEmpty {
                return controller.isLoadingArchive ? "LOADING…" : "00 TRKS"
            }
            let prefix = String(format: "%02d", count)
            let unit = hasTranscriptFilter ? (count == 1 ? "MATCH" : "MATCHES") : (count == 1 ? "TRK" : "TRKS")
            if totalRuntime >= 1 {
                return "\(prefix) \(unit) · \(totalRuntime.deckClockString)"
            }
            return "\(prefix) \(unit)"
        }()

        return HStack(spacing: 6) {
            Text(countText)
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .foregroundStyle(AppTheme.oledGreen.opacity(0.85))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .recessedWell(cornerRadius: 2.5, fill: AppTheme.oledTop)

            Spacer(minLength: 4)

            if !saved.isEmpty {
                Button {
                    let ids = Set(saved.flatMap { $0.meetings.map(\.id) })
                    pendingRemoval = TranscriptRemoval(ids: ids, section: nil, filtered: hasTranscriptFilter)
                } label: {
                    Text(hasTranscriptFilter ? "REM MATCHES" : "REM ALL")
                        .font(AppTheme.monoLabel(8, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.horizontal, 6.5)
                        .frame(height: 20)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                .disabled(searchPending)
                .help(hasTranscriptFilter ? "Remove matching saved transcripts…" : "Remove all saved transcripts…")
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 30)
        .background(
            LinearGradient(
                colors: [AppTheme.subBarTop, AppTheme.subBarBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.seam).frame(height: 1)
        }
    }

    // MARK: - Right Workspace (Expanded Mode)

    @ViewBuilder
    private func rightWorkspace(history: SpeakerHistory?, profile: RememberedSpeaker?) -> some View {
        VStack(spacing: 0) {
            alertBanners(compact: false)

            if let history {
                if let loadError = controller.recognition.loadError {
                    VoiceLibraryRecoveryStrip(
                        loadError: loadError,
                        resetError: voiceResetError,
                        onReset: {
                            do {
                                try controller.resetCorruptVoiceLibrary()
                                voiceResetError = nil
                            } catch {
                                voiceResetError = error.localizedDescription
                            }
                        }
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                }

                SpeakerHistoryView(
                    controller: controller,
                    profile: profile,
                    history: history,
                    search: $historySearch,
                    openTurn: openTurn
                )
            } else if let meeting = selectedMeeting {
                replayBar(for: meeting, compact: false)

                switch detailTab {
                case .transcript:
                    VStack(spacing: 0) {
                        TranscriptView(
                            controller: controller,
                            meeting: meeting,
                            isLive: selectedIsLive,
                            isCompact: false,
                            targetSegmentID: $transcriptTarget,
                            onBrowseSpeaker: browseSpeaker,
                            searchQuery: searchText,
                            activeTagFilter: selectedTag,
                            onSelectTag: toggleTagFilter,
                            onToast: { icon, text in showToast(icon: icon, text: text) },
                            statusBanner: AnyView(meetingDetailStatusBar(for: meeting, compact: false))
                        )

                        // Slim docked quick-ask bar at bottom of transcript (submitting opens Ask tab)
                        ExpandedQuickAskDock(
                            qaJob: controller.qaJob,
                            isLive: selectedIsLive && controller.phase.isRecording,
                            hasContent: !meeting.segments.isEmpty,
                            onSubmitQuestion: { question in
                                detailTab = .ask
                                controller.askQuestion(meetingID: meeting.id, question: question)
                            }
                        )
                        .id(meeting.id)
                    }
                case .summary:
                    summary(for: meeting, statusBanner: AnyView(meetingDetailStatusBar(for: meeting, compact: false)))
                case .notes:
                    notes(for: meeting, compact: false)
                case .ask where askAllCalls:
                    ArchiveAskView(
                        controller: controller,
                        job: controller.archiveQA,
                        unavailableReason: MeetingSummarizer.unavailableReason,
                        scopeSwitch: askScopeSwitch,
                        focus: $focus,
                        onOpen: { openTurn(meetingID: $0, segmentID: $1) },
                        onToast: { icon, text in showToast(icon: icon, text: text) }
                    )
                case .ask:
                    LiveMeetingQAView(
                        controller: controller,
                        qaJob: controller.qaJob,
                        onJump: { openTurn(meetingID: meeting.id, segmentID: $0) },
                        meeting: meeting,
                        isLive: selectedIsLive && controller.phase.isRecording,
                        unavailableReason: MeetingSummarizer.unavailableReason,
                        onToast: { icon, text in showToast(icon: icon, text: text) },
                        statusBanner: AnyView(meetingDetailStatusBar(for: meeting, compact: false)),
                        scopeSwitch: AnyView(askScopeSwitch),
                        focus: $focus
                    )
                    .id(meeting.id)
                }
            } else {
                StudioEmptyView(
                    scope: controller.captureScopeDescription,
                    captureShortLabel: controller.captureMode.shortLabel,
                    isBusy: controller.phase.isBusy,
                    onRecord: { controller.startLiveConferenceCall() },
                    onImport: { controller.importAudioFile() },
                    onDemo: { controller.startLiveDemoCall() }
                )
            }
        }
        .background(AppTheme.surfacePrimary)
    }

    private var askScopeSwitch: some View {
        HardwareRockerSwitch(
            selection: $askAllCalls,
            options: [.init(value: false, label: "THIS CALL"), .init(value: true, label: "ALL CALLS")],
            compact: true
        )
        .fixedSize()
    }

    @ViewBuilder
    private func replayBar(for meeting: MeetingRecord, compact: Bool) -> some View {
        if meeting.id != controller.activeMeetingID,
           controller.savedAudioIDs.contains(meeting.id) || controller.preparingAudioIDs.contains(meeting.id) {
            ReplayBar(player: controller.replay, controller: controller, meeting: meeting, compact: compact)
        }
    }

    private func notes(for meeting: MeetingRecord, compact: Bool) -> some View {
        MeetingNotesView(
            controller: controller,
            meeting: meeting,
            isLive: selectedIsLive && controller.phase.canStop,
            compact: compact,
            draft: Binding(get: { noteDrafts[meeting.id] ?? NoteDraft() },
                           set: { noteDrafts[meeting.id] = $0.text.isEmpty ? nil : $0 }),
            target: $noteTarget,
            focus: $focus,
            onJump: { openTurn(meetingID: meeting.id, segmentID: $0) }
        )
        .id(meeting.id)
    }

    private func perform(_ command: DeckCommand) {
        switch command {
        case .show(let tab):
            showVoices = false
            // The compact deck asks from its own strip instead of a tab.
            if tab == .ask, isCompactMode { focus = .ask } else { detailTab = tab }
        case .search:
            isCompactMode = false
            showVoices = false
            focus = .search
        case .ask:
            showVoices = false
            askAllCalls = false
            if !isCompactMode { detailTab = .ask }
            focus = .ask
        case .askAll:
            isCompactMode = false
            showVoices = false
            askAllCalls = true
            detailTab = .ask
            focus = .askAll
        case .addNote:
            showVoices = false
            detailTab = .notes
            focus = .note
        case .copyMarkdown:
            guard let meeting = selectedMeeting else { return }
            controller.copyMarkdownToClipboard(meeting: meeting)
            showToast(icon: "doc.on.doc", text: "Copied Markdown")
        case .step(let offset):
            // Moves through what the sidebar shows, so a search or tag filter applies.
            let ids = filteredMeetings.map(\.id)
            guard !ids.isEmpty else { return }
            let current = controller.selectedMeetingID.flatMap(ids.firstIndex)
            controller.selectedMeetingID = ids[current.map { max(0, min(ids.count - 1, $0 + offset)) } ?? 0]
        }
    }

    private func summary(for meeting: MeetingRecord, statusBanner: AnyView? = nil) -> some View {
        LiveSummaryView(
            controller: controller,
            meeting: meeting,
            isLive: selectedIsLive,
            onJump: { openTurn(meetingID: meeting.id, segmentID: $0) },
            onCopy: { showToast(icon: "doc.on.doc", text: "Copied summary") },
            statusBanner: statusBanner
        )
        .id(meeting.id)
    }

    // MARK: - Shared Hardware Menus & Buttons

    private func compactLanguageCode(_ lang: SupportedSpeechLanguage) -> String {
        let base = Locale(identifier: lang.id).language.languageCode?.identifier.uppercased()
        if let base, !base.isEmpty { return base }
        return String(lang.shortName.prefix(2)).uppercased()
    }

    private func captureModeMenu(height: CGFloat) -> some View {
        let mode = controller.captureMode
        return Menu {
            Toggle("Save Audio for Replay", isOn: $controller.savesAudio)
            CallPromptMenuItems(controller: controller)
            Divider()
            Picker("Audio Source", selection: $controller.captureMode) {
                ForEach(AudioCaptureMode.allCases) { option in
                    Label(option.menuTitle, systemImage: option.icon).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode.icon)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(AppTheme.inkSecondary)
                Text(mode.shortLabel)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.4)
                    .lineLimit(1)
                if controller.savesAudio {
                    HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 4.5)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: height)
        }
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Audio source: \(mode.description). \(controller.savesAudio ? "Audio is saved for replay." : "Audio isn’t saved.")")
    }

    private var languageMenu: some View {
        let current = controller.selectedLanguage
        let showArrowEN = !current.isEnglish && controller.liveTranslateToEnglish && current.translationState.canTranslateToEnglish
        let code = compactLanguageCode(current)
        return Menu {
            languageMenuItems
        } label: {
            HStack(spacing: 3) {
                Text(showArrowEN ? "\(code)→EN" : code)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.4)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: isCompactMode ? 25 : 28)
        }
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Spoken language (\(current.displayName)) and live English translation")
    }

    @ViewBuilder
    private var languageMenuItems: some View {
        let current = controller.selectedLanguage
        if ParakeetModel.language(for: current.id) != nil || controller.micUsesEnglish {
            if controller.parakeetInstalled {
                Text("Parakeet Ultra · On device")
            } else if controller.preparingParakeet {
                Text("Downloading Parakeet Ultra · Using Apple Speech")
            } else {
                Button("Retry Parakeet Ultra Download (630 MB)") { controller.prepareTranscriptionModel(forceRedownload: true) }
            }
        } else {
            Text("Apple Speech · On device")
        }
        Button("Meeting Vocabulary…", systemImage: "character.book.closed") { showVocabulary = true }
        Divider()
        if !current.isEnglish {
            if current.translationState.canTranslateToEnglish {
                Toggle("Live Translate to English", isOn: $controller.liveTranslateToEnglish)
                if controller.liveTranslateToEnglish {
                    Toggle("English Only", isOn: $controller.englishOnlyTranscript)
                }
                if current.translationState == .needsDownload {
                    Button {
                        controller.requestTranslationPackDownload()
                    } label: {
                        Label("Download \(current.shortName) → English Pack…", systemImage: "arrow.down.circle")
                    }
                }
            } else {
                Text("On-device English translation isn’t available for \(current.shortName).")
            }

            Toggle("My Microphone Speaks English", isOn: $controller.micUsesEnglish)
            Divider()
        } else if controller.selectedMeeting?.hasTranslations == true {
            Toggle("English Only", isOn: $controller.englishOnlyTranscript)
            Divider()
        }

        Picker("Spoken Language", selection: $controller.selectedLanguageIdentifier) {
            ForEach(controller.supportedLanguages) { lang in
                Text(languageMenuLabel(for: lang)).tag(lang.id)
            }
        }
        .pickerStyle(.inline)
    }

    private func languageMenuLabel(for lang: SupportedSpeechLanguage) -> String {
        switch lang.translationState {
        case .alreadyEnglish, .installed:
            return lang.displayName
        case .needsDownload:
            return "\(lang.displayName) · Download EN"
        case .unsupported:
            return "\(lang.displayName) · Transcript only"
        }
    }

    private func exportMenu(for meeting: MeetingRecord) -> some View {
        Menu {
            Button {
                controller.copyMarkdownToClipboard(meeting: meeting)
                showToast(icon: "doc.on.doc", text: "Copied Markdown")
            } label: {
                Label("Copy as Markdown", systemImage: "doc.on.doc")
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(
                    meeting.formattedTranscriptText(englishOnly: controller.englishOnlyTranscript),
                    forType: .string
                )
                showToast(icon: "text.alignleft", text: "Copied Plain Transcript")
            } label: {
                Label("Copy Plain Transcript", systemImage: "text.alignleft")
            }
            .disabled(meeting.segments.isEmpty)

            Divider()

            Button {
                controller.exportMarkdownFile(meeting: meeting)
            } label: {
                Label("Export Markdown…", systemImage: "square.and.arrow.up")
            }
            AutomaticExportMenu(export: controller.automaticExport)
        } label: {
            HStack(spacing: 4) {
                Text("EXPORT")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 9)
            .frame(height: 28)
        }
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Copy or export recording")
    }

    // MARK: - Alert Banners

    @ViewBuilder
    private func alertBanners(compact: Bool) -> some View {
        let pad: CGFloat = compact ? 8 : 14
        let bannerTransition: AnyTransition = reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity)

        if let interruption = controller.interruptionBanner {
            ErrorStrip(
                message: interruption,
                accentColor: AppTheme.signalOrange,
                pulsingLED: true
            )
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(bannerTransition)
        }

        if let saveError = controller.saveErrorBanner {
            ErrorStrip(
                message: saveError,
                accentColor: AppTheme.ledAmber
            )
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(bannerTransition)
        }

        if let unreadableMessage = unreadableMeetingsMessage {
            ErrorStrip(
                message: unreadableMessage,
                accentColor: AppTheme.ledAmber,
                actionTitle: "SHOW IN FINDER",
                onAction: { controller.revealUnreadableMeetingsInFinder() },
                onDismiss: {
                    animateIfAllowed(.easeOut(duration: 0.18)) {
                        controller.dismissUnreadableMeetingsNotice()
                    }
                }
            )
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(bannerTransition)
        }

        if let error = controller.errorBanner,
           !(showVoices && !compact && controller.recognition.loadError == error) {
            ErrorStrip(
                message: error,
                onDismiss: {
                    animateIfAllowed(.easeOut(duration: 0.18)) {
                        controller.errorBanner = nil
                    }
                }
            )
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(bannerTransition)
        }

        if controller.phase == .recording(.liveCall) && controller.isRemoteTapActive {
            CallAudioNotice(meters: controller.meters, horizontalPadding: pad)
        }

        if controller.phase == .recording(.liveCall) && controller.isMicCaptureActive {
            MicAudioNotice(meters: controller.meters, horizontalPadding: pad)
        }

        if let notice = controller.translationPackNotice {
            TranslationNoticeStrip(
                message: notice,
                canDownload: controller.selectedLanguageNeedsTranslationDownload,
                onDownload: { controller.requestTranslationPackDownload() },
                onDismiss: {
                    animateIfAllowed(.easeOut(duration: 0.18)) {
                        controller.translationPackNotice = nil
                    }
                }
            )
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(bannerTransition)
        }
    }

    @ViewBuilder
    private func meetingDetailStatusBar(for meeting: MeetingRecord, compact: Bool) -> some View {
        if meeting.id != controller.activeMeetingID {
            let pad: CGFloat = compact ? 8 : 14
            if meeting.isPartialImport {
                let label = meeting.partialImportStatusText ?? "Partial import"
                HStack(spacing: 7) {
                    MeetingStatusBadge(text: label)
                    if let failure = meeting.importFailureMessage, !failure.isEmpty {
                        Text(failure)
                            .font(.system(size: 11))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, pad)
                .padding(.top, 8)
                .help(meeting.importFailureMessage ?? label)
            } else if meeting.isInterrupted {
                let tooltip = "Recording ended before Stop finished, so the last few seconds may be missing."
                HStack(spacing: 7) {
                    MeetingStatusBadge(text: "INTERRUPTED")
                    if !compact {
                        Text(tooltip)
                            .font(.system(size: 11))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, pad)
                .padding(.top, 8)
                .help(tooltip)
            }
        }
    }

    // MARK: - Actions & Navigation Helpers

    private func openTurn(meetingID: UUID, segmentID: UUID) {
        searchText = ""
        selectedTag = nil
        controller.selectedMeetingID = meetingID
        showVoices = false
        let meeting = controller.selectedMeeting
        if meeting?.userNotes.contains(where: { $0.id == segmentID }) == true {
            noteTarget = segmentID
            detailTab = .notes
            return
        }
        transcriptTarget = segmentID
        // Line up the replay with the sentence, ready for Play.
        if !controller.replay.isPlaying, let line = meeting?.segments.first(where: { $0.id == segmentID }) {
            controller.seekReplay(meetingID, to: line.startTime)
        }
        detailTab = .transcript
    }

    private func browseSpeaker(_ id: UUID) {
        speakerSearch = ""
        historySearch = ""
        selectedProfileID = id
        showVoices = true
    }

    private func toggleTagFilter(_ tag: String) {
        animateIfAllowed(.easeOut(duration: 0.15)) {
            if selectedTag?.caseInsensitiveCompare(tag) == .orderedSame {
                selectedTag = nil
            } else {
                selectedTag = tag
            }
        }
    }

    @ViewBuilder
    private func contextMenu(for meeting: MeetingRecord) -> some View {
        Button {
            titleDraft = meeting.title
            renamingMeetingID = meeting.id
        } label: {
            Label("Rename…", systemImage: "pencil")
        }

        Menu {
            ForEach(controller.allTags, id: \.self) { tag in
                let hasTag = meeting.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
                Button {
                    controller.toggleTag(tag, on: meeting.id)
                } label: {
                    if hasTag {
                        Label(tag, systemImage: "checkmark")
                    } else {
                        Text(tag)
                    }
                }
            }
            if !controller.allTags.isEmpty {
                Divider()
            }
            Button {
                tagDraft = ""
                taggingMeetingID = meeting.id
            } label: {
                Label("Add Tag…", systemImage: "plus")
            }
        } label: {
            Label("Tags", systemImage: "tag")
        }

        Button {
            controller.copyMarkdownToClipboard(meeting: meeting)
            showToast(icon: "doc.on.doc", text: "Copied Markdown")
        } label: {
            Label("Copy as Markdown", systemImage: "doc.on.doc")
        }

        Button {
            controller.exportMarkdownFile(meeting: meeting)
        } label: {
            Label("Export Markdown…", systemImage: "square.and.arrow.up")
        }

        Divider()

        if controller.savedAudioIDs.contains(meeting.id) {
            Button {
                controller.revealAudioInFinder(for: meeting.id)
            } label: {
                Label("Show Audio in Finder", systemImage: "waveform")
            }
            Button {
                controller.deleteAudio(for: meeting.id)
                showToast(icon: "trash", text: "Moved audio to Trash")
            } label: {
                Label("Delete Audio, Keep Transcript", systemImage: "waveform.slash")
            }
        }

        Button(role: .destructive) {
            removeTranscripts([meeting.id])
        } label: {
            Label("Remove Transcript", systemImage: "trash")
        }
        .disabled(meeting.id == controller.activeMeetingID || searchPending)
    }

    private func removeTranscripts(_ ids: Set<UUID>) {
        let selection = controller.selectedMeetingID
        let removed = controller.deleteMeetings(ids: ids)
        guard let first = removed.first else { return }
        recentlyDeleted = (removed, selection)
        if controller.meetings.isEmpty { searchText = "" }
        let label = first.title.count > 24 ? String(first.title.prefix(23)) + "…" : first.title
        let message = removed.count == 1 ? "Removed “\(label)”" : "Removed \(removed.count) transcripts"
        let undoToast = ToastMessage(icon: "trash", text: message, actionTitle: "Undo")
        pendingUndoToast = undoToast
        undoExpireTask?.cancel()
        undoExpireTask = Task {
            try? await Task.sleep(for: .seconds(5.0))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                recentlyDeleted = nil
                pendingUndoToast = nil
                if toast?.id == undoToast.id {
                    toast = nil
                }
            }
        }
        presentToast(undoToast, duration: 5.0)
    }

    private func undoLastDelete() {
        guard let deleted = recentlyDeleted else { return }
        undoExpireTask?.cancel()
        undoExpireTask = nil
        recentlyDeleted = nil
        pendingUndoToast = nil
        controller.restoreMeetings(deleted.meetings, selecting: deleted.selection)
        let count = deleted.meetings.count
        showToast(icon: "arrow.uturn.backward", text: count == 1 ? "Restored transcript" : "Restored \(count) transcripts")
    }

    private func showToast(icon: String, text: String, actionTitle: String? = nil, duration: TimeInterval = 1.8) {
        presentToast(ToastMessage(icon: icon, text: text, actionTitle: actionTitle), duration: duration)
    }

    private func presentToast(_ message: ToastMessage, duration: TimeInterval) {
        toastDismissTask?.cancel()
        toast = message
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard toast?.id == message.id else { return }
                if message.actionTitle == nil, recentlyDeleted != nil, let undoToast = pendingUndoToast {
                    toast = undoToast
                } else {
                    toast = nil
                }
            }
        }
    }
}

// MARK: - Compact Head Deck Recessed Winamp LCD (20 Hz Isolated)

private struct CompactHeadOLED: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var meters: LiveMeters
    let meeting: MeetingRecord?
    let isLive: Bool

    private var paused: Bool { isLive && controller.phase.isPaused }
    private var recording: Bool { isLive && controller.phase.isRecording }

    private var isDualInputLive: Bool {
        guard isLive else { return false }
        switch controller.phase {
        case .recording(.liveCall), .paused(.liveCall):
            return controller.activeCaptureMode.capturesSystemAudio
                && controller.activeCaptureMode.capturesMicrophone
        default:
            return false
        }
    }

    private var clockText: String {
        if isLive && controller.phase.canStop {
            return meters.elapsedSeconds.deckClockString
        }
        if let meeting, meeting.durationSeconds > 0 {
            return meeting.formattedDuration
        }
        return "00:00"
    }

    private var tickerText: String {
        if isLive, let meeting {
            return meeting.title.uppercased()
        }
        if let meeting {
            return meeting.title.uppercased()
        }
        return "*** MEETING PONY · READY ***"
    }

    private var langCode: String {
        Locale(identifier: controller.selectedLanguage.id).language.languageCode?.identifier.uppercased() ?? "EN"
    }

    private var speakerBadge: String {
        if let meeting, !meeting.speakers.isEmpty {
            return "\(meeting.speakers.count) SPK"
        }
        return "STBY"
    }

    private var engineBadge: String {
        if isLive && controller.phase.canStop {
            return controller.transcriptionEngineLabel.uppercased()
        }
        return controller.captureMode.shortLabel
    }

    var body: some View {
        RecessedOLEDWell(cornerRadius: 3) {
            VStack(spacing: 6) {
                // Row 1: Classic Winamp LCD Clock + Segmented LED Spectrum Analyzer
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            HardwareLED(
                                color: paused ? AppTheme.ledAmber : (recording ? AppTheme.signalOrange : AppTheme.ledMint),
                                isOn: recording || paused || !controller.phase.isBusy,
                                size: 6,
                                pulsing: recording
                            )
                            LCDClockReadout(
                                text: clockText,
                                fontSize: 21,
                                tint: recording ? AppTheme.oledGreen : (paused ? AppTheme.ledAmber : AppTheme.oledInk),
                                glowColor: recording ? AppTheme.ledMint : (paused ? AppTheme.ledAmber : AppTheme.ledBlue),
                                isLit: recording || paused || meeting != nil
                            )
                        }

                        // Micro Winamp kbps/kHz-style telemetry badges
                        HStack(spacing: 4) {
                            WinampTelemetryBadge(
                                text: engineBadge,
                                tint: recording ? AppTheme.ledMint : AppTheme.oledDim,
                                isLit: recording
                            )
                            WinampTelemetryBadge(
                                text: speakerBadge,
                                tint: recording ? AppTheme.signalOrange : AppTheme.ledBlue,
                                isLit: (meeting?.speakers.isEmpty == false)
                            )
                            WinampTelemetryBadge(
                                text: langCode,
                                tint: AppTheme.ledAmber,
                                isLit: true
                            )
                        }
                    }

                    Spacer(minLength: 6)

                    if recording || paused {
                        LiveSpectrumBars(
                            meters: meters,
                            isActive: recording,
                            barCount: 10,
                            maxHeight: 24,
                            barWidth: 3.0,
                            spacing: 2,
                            showInputSplit: isDualInputLive
                        )
                    } else {
                        VStack(alignment: .trailing, spacing: 3) {
                            VectorPonyMascot(isTrotting: false, size: CGSize(width: 28, height: 18))
                            Text("ON-DEV")
                                .font(AppTheme.monoLabel(7, weight: .bold))
                                .tracking(0.8)
                                .foregroundStyle(AppTheme.oledGreen.opacity(0.65))
                        }
                    }
                }

                // Row 2: Recessed Winamp Track Marquee Strip
                HStack(spacing: 6) {
                    Text(recording ? "▶" : (paused ? "❚❚" : "■"))
                        .font(AppTheme.monoLabel(7.5, weight: .bold))
                        .foregroundStyle(recording ? AppTheme.ledMint : (paused ? AppTheme.ledAmber : AppTheme.oledDim))
                    Text(tickerText)
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(recording ? AppTheme.oledGreen : AppTheme.oledInk.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
                .background(AppTheme.marqueeWell, in: RoundedRectangle(cornerRadius: 2))
                .overlay(
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(AppTheme.oledBorderLight.opacity(0.28), lineWidth: 0.75)
                )

                if isDualInputLive {
                    DualInputMeterStrip(
                        meters: meters,
                        isActive: recording,
                        compact: false
                    )
                }

                if isLive, let progress = meters.demoProgress {
                    WinampProgressSlider(progress: progress, height: 9)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
        }
    }
}

// MARK: - Expanded Control Deck Always-On Winamp Status LCD (20 Hz Isolated)

private struct ExpandedDeckOLED: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var meters: LiveMeters
    let meeting: MeetingRecord?
    var isDualInput: Bool = false

    private var isLiveSession: Bool { controller.phase.canStop }
    private var paused: Bool { controller.phase.isPaused }
    private var recording: Bool { controller.phase.isRecording }

    private var clockText: String {
        if isLiveSession {
            return meters.elapsedSeconds.deckClockString
        }
        if let meeting, meeting.durationSeconds > 0 {
            return meeting.formattedDuration
        }
        return "00:00"
    }

    private var marqueeText: String {
        if isLiveSession, let meeting {
            return meeting.title.uppercased()
        }
        if let meeting {
            return meeting.title.uppercased()
        }
        return "READY · \(controller.captureMode.shortLabel)"
    }

    var body: some View {
        RecessedOLEDWell(cornerRadius: 3) {
            ViewThatFits(in: .horizontal) {
                oledContent(showMarquee: true)
                    .frame(minWidth: 245, maxWidth: 340)
                oledContent(showMarquee: false)
                    .fixedSize()
            }
            .frame(height: 28)
        }
        .layoutPriority(-1)
    }

    @ViewBuilder
    private func oledContent(showMarquee: Bool) -> some View {
        HStack(spacing: 8) {
            switch controller.phase {
            case .starting:
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5, pulsing: true)
                Text("STARTING…")
                    .font(AppTheme.monoLabel(10, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.ledAmber)
                    .fixedSize()
            case .finalizing:
                HardwareLED(color: AppTheme.ledBlue, isOn: true, size: 5.5, pulsing: true)
                Text("SAVING…")
                    .font(AppTheme.monoLabel(10, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.ledBlue)
                    .fixedSize()
            case .recording, .paused:
                HardwareLED(
                    color: paused ? AppTheme.ledAmber : AppTheme.signalOrange,
                    isOn: true,
                    size: 5.5,
                    pulsing: !paused
                )
                LCDClockReadout(
                    text: clockText,
                    fontSize: 13.5,
                    tint: paused ? AppTheme.ledAmber : AppTheme.oledGreen,
                    glowColor: paused ? AppTheme.ledAmber : AppTheme.ledMint,
                    isLit: true
                )

                if isDualInput {
                    DualInputMeterStrip(
                        meters: meters,
                        isActive: !paused,
                        compact: true
                    )
                } else {
                    LiveSpectrumBars(
                        meters: meters,
                        isActive: !paused,
                        barCount: showMarquee ? 9 : 7,
                        maxHeight: 16,
                        barWidth: 2.5,
                        spacing: 1.5
                    )
                }

                if showMarquee {
                    Rectangle()
                        .fill(AppTheme.oledBorderLight.opacity(0.35))
                        .frame(width: 1, height: 14)

                    Text(marqueeText)
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.oledGreen.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 2)
                }

                WinampTelemetryBadge(
                    text: paused ? "PAU" : "REC",
                    tint: paused ? AppTheme.ledAmber : AppTheme.signalOrange
                )
            case .idle:
                HardwareLED(
                    color: AppTheme.ledMint,
                    isOn: meeting != nil,
                    size: 5
                )
                LCDClockReadout(
                    text: clockText,
                    fontSize: 13.5,
                    tint: meeting != nil ? AppTheme.oledGreen.opacity(0.92) : AppTheme.oledDim,
                    glowColor: AppTheme.ledMint,
                    isLit: meeting != nil
                )

                LiveSpectrumBars(
                    meters: meters,
                    isActive: false,
                    barCount: showMarquee ? 7 : 5,
                    maxHeight: 15,
                    barWidth: 2.5,
                    spacing: 1.5
                )

                if showMarquee {
                    Rectangle()
                        .fill(AppTheme.oledBorderLight.opacity(0.35))
                        .frame(width: 1, height: 14)

                    Text(marqueeText)
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(meeting != nil ? AppTheme.oledInk.opacity(0.82) : AppTheme.oledDim)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 2)
                }

                if let meeting, !meeting.speakers.isEmpty {
                    WinampTelemetryBadge(
                        text: "\(meeting.speakers.count) SPK",
                        tint: AppTheme.signalOrange
                    )
                } else {
                    WinampTelemetryBadge(
                        text: "STBY",
                        tint: AppTheme.ledMint
                    )
                }
            }
        }
        .padding(.horizontal, 9)
    }
}

// MARK: - Compact Call Mode Quick Ask Module

private struct CompactQuickAskModule: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var qaJob: QAJob
    let onJump: (UUID) -> Void
    let meeting: MeetingRecord
    let isLive: Bool
    @Binding var questionDraft: String
    @Binding var focus: DeckFocus?
    @Binding var showAnswerCard: Bool
    let onExpandToAsk: () -> Void
    var onToast: (String, String) -> Void

    private var isAskingHere: Bool { qaJob.isRunning && qaJob.meetingID == meeting.id }
    private var canAsk: Bool { !qaJob.isRunning && !meeting.segments.isEmpty }
    private var canType: Bool { canAsk && MeetingSummarizer.unavailableReason == nil }
    private var latestEntry: MeetingQAEntry? { meeting.qaHistory.last }

    var body: some View {
        VStack(spacing: 0) {
            if showAnswerCard && (isAskingHere || latestEntry != nil || (qaJob.error != nil && qaJob.meetingID == meeting.id)) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        HardwareLED(
                            color: isAskingHere ? AppTheme.signalOrange : AppTheme.ledMint,
                            isOn: true,
                            size: 5,
                            pulsing: isAskingHere
                        )
                        Text(isAskingHere ? "ANSWERING…" : (latestEntry?.question ?? "ANSWER"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(AppTheme.ink)
                            .lineLimit(1)
                        Spacer()
                        Button("OPEN") { onExpandToAsk() }
                            .buttonStyle(.plain)
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                        Button {
                            showAnswerCard = false
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(AppTheme.inkTertiary)
                        }
                        .buttonStyle(.plain)
                    }

                    ScrollView {
                        if isAskingHere {
                            HStack {
                                Text("READING TRANSCRIPT…")
                                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                                    .foregroundStyle(AppTheme.inkTertiary)
                                Spacer()
                                Button {
                                    controller.cancelQuestion()
                                } label: {
                                    Text("CANCEL")
                                        .font(AppTheme.monoLabel(8, weight: .bold))
                                        .foregroundStyle(AppTheme.inkSecondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                }
                                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                            }
                        } else if let error = qaJob.error, qaJob.meetingID == meeting.id {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(AppTheme.ledAmber)
                        } else if let entry = latestEntry {
                            if let edit = meeting.editedAt, edit > entry.askedAt {
                                Text("Transcript edited since this answer")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.ledAmber)
                            }
                            MarkdownText(text: entry.answer, citations: entry.citations ?? [], onJump: onJump)
                        }
                    }
                    .frame(maxHeight: 118)
                }
                .padding(9)
                .background(AppTheme.surfacePrimary)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AppTheme.hairline).frame(height: 1)
                }
            }

            HStack(spacing: 5) {
                HStack(spacing: 5) {
                    Text(">")
                        .font(AppTheme.monoLabel(10, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                    TextField(isLive ? "Ask live call…" : "Ask about this call…", text: $questionDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(AppTheme.ink)
                        .disabled(!canType)
                        .deckFocus(.ask, $focus)
                        .onSubmit { submit(questionDraft) }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .recessedWell(cornerRadius: 3)

                let trimmed = questionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    Button {
                        submit(trimmed)
                    } label: {
                        Image(systemName: "return")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 24)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                    .disabled(!canType)
                } else {
                    Button {
                        submit(isLive
                               ? "Catch me up on what has been discussed so far, especially the last few minutes."
                               : "What are the top 3 takeaways from this meeting?")
                    } label: {
                        Text(isLive ? "CATCH UP" : "RECAP")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .tracking(0.5)
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .disabled(!canAsk)
                }
            }
            .padding(6.5)
        }
    }

    private func submit(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canAsk else { return }
        questionDraft = ""
        showAnswerCard = true
        controller.askQuestion(meetingID: meeting.id, question: trimmed)
    }
}

// MARK: - Expanded Transcript Bottom Quick-Ask Dock

private struct ExpandedQuickAskDock: View {
    @ObservedObject var qaJob: QAJob
    let isLive: Bool
    let hasContent: Bool
    let onSubmitQuestion: (String) -> Void
    @State private var draft = ""

    private var unavailable: Bool { MeetingSummarizer.unavailableReason != nil }
    private var canAsk: Bool { hasContent && !qaJob.isRunning }
    private var canSubmit: Bool { canAsk && !unavailable }

    var body: some View {
        HStack(spacing: 7) {
            HStack(spacing: 6) {
                Text(">")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)

                TextField(isLive ? "Ask live call…" : "Ask a question about this transcript…", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(AppTheme.ink)
                    .disabled(!canSubmit)
                    .onSubmit { send(draft) }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .recessedWell(cornerRadius: 3)

            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    send(isLive
                         ? "Catch me up on what has been discussed so far, especially the last few minutes."
                         : "List every action item, who owns it, and any deadline mentioned.")
                } label: {
                    Text(isLive ? "CATCH UP" : "ACTIONS")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 27)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .disabled(!canAsk)
            } else {
                Button {
                    send(draft)
                } label: {
                    Text("ASK")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 27)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .disabled(!canSubmit)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            LinearGradient(
                colors: [AppTheme.subBarTop, AppTheme.subBarBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.seam).frame(height: 1)
        }
    }

    private func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canAsk, !unavailable || NotesRequest.question(trimmed) != nil else { return }
        draft = ""
        onSubmitQuestion(trimmed)
    }
}

// MARK: - Sidebar Search Field & Tag Bar

struct SidebarSearchField: View {
    @Binding var text: String
    var prompt = "Search…"
    var focus: Binding<DeckFocus?> = .constant(nil)

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AppTheme.inkTertiary)

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .deckFocus(.search, focus)
                .font(.system(size: 11.5))
                .foregroundStyle(AppTheme.ink)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(AppTheme.inkTertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .recessedWell(cornerRadius: 4)
    }
}

private struct SidebarTagFilterBar: View {
    let tags: [String]
    @Binding var selectedTag: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                tagPill(title: "ALL", isSelected: selectedTag == nil) {
                    if reduceMotion {
                        selectedTag = nil
                    } else {
                        withAnimation(.easeOut(duration: 0.12)) { selectedTag = nil }
                    }
                }
                ForEach(tags, id: \.self) { tag in
                    let isSelected = selectedTag?.caseInsensitiveCompare(tag) == .orderedSame
                    tagPill(title: "#\(tag.uppercased())", isSelected: isSelected) {
                        if reduceMotion {
                            selectedTag = isSelected ? nil : tag
                        } else {
                            withAnimation(.easeOut(duration: 0.12)) { selectedTag = isSelected ? nil : tag }
                        }
                    }
                }
            }
            .padding(.horizontal, 7)
        }
    }

    private func tagPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppTheme.monoLabel(8, weight: .bold))
                .tracking(0.4)
                .foregroundStyle(isSelected ? AppTheme.activeHighlight : AppTheme.inkSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    isSelected ? AppTheme.signalOrange.opacity(0.18) : AppTheme.wellFill,
                    in: RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .strokeBorder(isSelected ? AppTheme.signalOrange.opacity(0.75) : AppTheme.hairline, lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Winamp Playlist (PL) Archive Row

private struct MeetingRow: View {
    enum Activity: Equatable {
        case saved
        case starting
        case recording
        case paused
        case saving
    }

    let trackNumber: Int
    let meeting: MeetingRecord
    let activity: Activity
    let isActive: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    var onDelete: (() -> Void)? = nil

    @State private var isHovered = false

    private var statusBadgeInfo: (label: String, tooltip: String)? {
        guard !isActive else { return nil }
        if meeting.isPartialImport {
            let label = meeting.partialImportStatusText ?? "Partial import"
            return (label, meeting.importFailureMessage ?? label)
        }
        if meeting.isInterrupted {
            return ("INTERRUPTED", "Recording ended before Stop finished, so the last few seconds may be missing.")
        }
        return nil
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    switch activity {
                    case .paused:
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                    case .recording:
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                    case .starting, .saving:
                        HardwareLED(color: AppTheme.inkTertiary, isOn: true, size: 5)
                    case .saved:
                        Text(String(format: "%02d.", trackNumber))
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(isSelected ? AppTheme.signalOrange : AppTheme.inkTertiary.opacity(0.8))
                            .fixedSize()
                    }

                    Text(meeting.title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AppTheme.oledInk : AppTheme.inkSecondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if isHovered, let onDelete {
                        Button {
                            onDelete()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(AppTheme.inkTertiary)
                                .frame(width: 16, height: 14)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Remove transcript")
                    } else if meeting.durationSeconds > 0 && activity == .saved {
                        Text(meeting.formattedDuration)
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(isSelected ? AppTheme.oledGreen : AppTheme.inkTertiary)
                    }
                }

                HStack(spacing: 5) {
                    Text(metaText)
                        .font(AppTheme.monoLabel(8, weight: .medium))
                        .foregroundStyle(metaColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    SpeakerDotCluster(speakers: meeting.speakers)
                }
                .padding(.leading, activity == .saved ? 20 : 10)

                if let badge = statusBadgeInfo {
                    MeetingStatusBadge(text: badge.label, compact: true)
                        .padding(.leading, 20)
                        .help(badge.tooltip)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(isSelected ? AppTheme.selectedRow : (isHovered ? AppTheme.hoverRow : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .strokeBorder(isSelected ? AppTheme.signalOrange.opacity(0.35) : .clear, lineWidth: 0.75)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(AppTheme.signalOrange)
                        .frame(width: 2.5)
                        .padding(.vertical, 2)
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(meeting.title)
    }

    private var metaColor: Color {
        switch activity {
        case .recording: return AppTheme.signalOrange
        case .paused: return AppTheme.ledAmber
        case .starting, .saving, .saved: return AppTheme.inkTertiary
        }
    }

    private var metaText: String {
        switch activity {
        case .starting:
            return "Starting · \(meeting.sourceName)"
        case .recording:
            return "Recording · \(meeting.sourceName)"
        case .paused:
            return "Paused · \(meeting.formattedDuration)"
        case .saving:
            return meeting.durationSeconds > 0 ? "Saving · \(meeting.formattedDuration)" : "Saving…"
        case .saved:
            let calendar = Calendar.current
            if calendar.isDateInToday(meeting.createdAt) || calendar.isDateInYesterday(meeting.createdAt) {
                return meeting.createdAt.formatted(date: .omitted, time: .shortened)
            }
            return meeting.createdAt.formatted(date: .abbreviated, time: .omitted)
        }
    }
}

// MARK: - File Drop Overlay

struct FileDropOverlay: View {
    let isBusy: Bool

    private var tint: Color { isBusy ? AppTheme.ledAmber : AppTheme.signalOrange }

    var body: some View {
        ZStack {
            AppTheme.windowBackdrop.opacity(0.82)
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(tint, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                .padding(8)
            RecessedOLEDWell(cornerRadius: 4) {
                VStack(spacing: 8) {
                    Image(systemName: isBusy ? "hourglass" : "waveform.badge.plus")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(isBusy ? "BUSY" : "DROP TO TRANSCRIBE")
                        .font(AppTheme.monoLabel(12, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(AppTheme.ink)
                    Text(isBusy ? "Finish the current recording or import first." : "One audio or video file")
                        .font(.system(size: 12))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
            }
            .fixedSize()
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Empty Ready Views (Expanded & Compact)

private struct StudioEmptyView: View {
    let scope: String
    let captureShortLabel: String
    let isBusy: Bool
    let onRecord: () -> Void
    let onImport: () -> Void
    let onDemo: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Aligned 34px Sub-Toolbar matching Left Rail
            DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
                HardwareLED(color: AppTheme.ledMint, isOn: true, size: 5)
                Text("DECK STANDBY")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.inkSecondary)
                WinampTelemetryBadge(text: captureShortLabel, tint: AppTheme.ledMint)
                WinampTelemetryBadge(text: "ON-DEVICE", tint: AppTheme.oledDim, isLit: false)
                Spacer()
            }

            VStack(spacing: 16) {
                RecessedOLEDWell(cornerRadius: 4) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            HStack(spacing: 6) {
                                HardwareLED(color: AppTheme.ledMint, isOn: true, size: 6)
                                Text("READY · ON-DEVICE")
                                    .font(AppTheme.monoLabel(9, weight: .bold))
                                    .tracking(0.9)
                                    .foregroundStyle(AppTheme.ledMint)
                            }
                            Spacer()
                            VectorPonyMascot(isTrotting: false)
                        }

                        Text("Listen to any call")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(AppTheme.oledInk)

                        Text("\(scope). Your microphone is recorded even when you’re muted in a call. Pause to stop both inputs.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(AppTheme.oledDim)

                        Text("Transcripts are saved on this Mac; raw audio is not kept.")
                            .font(AppTheme.monoLabel(9.5, weight: .medium))
                            .foregroundStyle(AppTheme.oledDim.opacity(0.85))

                        HStack(spacing: 8) {
                            Button(action: onRecord) {
                                HStack(spacing: 6) {
                                    Circle().fill(.white).frame(width: 6.5, height: 6.5)
                                    Text("START RECORDING  ⌘R")
                                        .font(AppTheme.monoLabel(10, weight: .bold))
                                        .tracking(0.5)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 13)
                                .frame(height: 30)
                            }
                            .buttonStyle(HardwareKeyButtonStyle(variant: .orange))

                            Button(action: onImport) {
                                Text("IMPORT FILE…")
                                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                                    .foregroundStyle(AppTheme.ink)
                                    .padding(.horizontal, 11)
                                    .frame(height: 30)
                            }
                            .buttonStyle(HardwareKeyButtonStyle())

                            Button(action: onDemo) {
                                Text("RUN DEMO")
                                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                                    .foregroundStyle(AppTheme.inkSecondary)
                                    .padding(.horizontal, 11)
                                    .frame(height: 30)
                            }
                            .buttonStyle(HardwareKeyButtonStyle())
                        }
                        .padding(.top, 2)
                    }
                    .padding(20)
                }
                .frame(maxWidth: 500)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(isBusy)
        }
    }
}

private struct CompactReadyView: View {
    let scope: String
    let isBusy: Bool
    let onRecord: () -> Void
    let onImport: () -> Void
    let onDemo: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            VectorPonyMascot(isTrotting: false)
            Text("Ready to transcribe")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(AppTheme.ink)
            Text("\(scope)\nYour mic is recorded even when muted in a call.")
                .font(AppTheme.monoLabel(9.5, weight: .medium))
                .foregroundStyle(AppTheme.inkTertiary)
                .multilineTextAlignment(.center)
            Text("Transcripts are saved on this Mac; raw audio is not kept.")
                .font(AppTheme.monoLabel(9, weight: .medium))
                .foregroundStyle(AppTheme.inkTertiary.opacity(0.85))
                .multilineTextAlignment(.center)
            HStack(spacing: 6) {
                Button(action: onImport) {
                    Text("IMPORT…")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                }
                .buttonStyle(HardwareKeyButtonStyle())

                Button(action: onDemo) {
                    Text("RUN DEMO")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                }
                .buttonStyle(HardwareKeyButtonStyle())
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.surfacePrimary)
        .disabled(isBusy)
    }
}

// MARK: - Compact Hardware Alert Strips

private struct MeetingStatusBadge: View {
    let text: String
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            HardwareLED(color: AppTheme.ledAmber, isOn: true, size: compact ? 4 : 4.5)
            Text(text)
                .font(AppTheme.monoLabel(compact ? 8 : 8.5, weight: .bold))
                .tracking(0.4)
                .foregroundStyle(AppTheme.ledAmber)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, compact ? 5 : 6)
        .padding(.vertical, compact ? 2 : 2.5)
        .background(AppTheme.ledAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(AppTheme.ledAmber.opacity(0.35), lineWidth: 0.75)
        )
    }
}

private struct CallAudioNotice: View {
    @ObservedObject var meters: LiveMeters
    var horizontalPadding: CGFloat = 14
    @State private var dismissed = false

    private let message = "No system audio yet. If sound is playing, check Meeting Pony in System Settings → Privacy & Security → Screen & System Audio Recording. A rebuilt copy may need to be removed from that list and allowed again."

    var body: some View {
        if !dismissed && meters.waitingForRemoteAudio {
            ErrorStrip(
                message: message,
                onDismiss: {
                    dismissed = true
                }
            )
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 8)
        }
    }
}

private struct MicAudioNotice: View {
    @ObservedObject var meters: LiveMeters
    var horizontalPadding: CGFloat = 14
    @State private var dismissed = false

    private let message = "No microphone sound detected for 15 seconds. Check your microphone mute switch, selected input in System Settings → Sound, or microphone permission."

    var body: some View {
        Group {
            if !dismissed && meters.isMicrophoneSilent {
                ErrorStrip(
                    message: message,
                    onDismiss: {
                        dismissed = true
                    }
                )
                .padding(.horizontal, horizontalPadding)
                .padding(.top, 8)
            }
        }
        .onChange(of: meters.isMicrophoneSilent) { _, isSilent in
            if !isSilent {
                dismissed = false
            }
        }
    }
}

private struct VoiceLibraryRecoveryStrip: View {
    let loadError: String
    let resetError: String?
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                Text(loadError)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AppTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                Button(action: onReset) {
                    Text("MOVE ASIDE & RESET")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
            }

            Text("Backs up the unreadable voice file aside so voice features work again.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)

            if let resetError {
                Text(resetError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.signalOrange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(AppTheme.ledAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.ledAmber.opacity(0.42), lineWidth: 1)
        )
    }
}

private struct ErrorStrip: View {
    let message: String
    var accentColor: Color = AppTheme.ledAmber
    var pulsingLED: Bool = false
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            HardwareLED(color: accentColor, isOn: true, size: 5.5, pulsing: pulsingLED)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
            if let actionTitle, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(HardwareKeyButtonStyle())
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(accentColor.opacity(0.42), lineWidth: 1)
        )
    }
}

private struct TranslationNoticeStrip: View {
    let message: String
    let canDownload: Bool
    let onDownload: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5.5)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(2)
            Spacer()
            if canDownload {
                Button(action: onDownload) {
                    Text("DOWNLOAD…")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(AppTheme.inkSecondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AppTheme.signalOrange.opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.signalOrange.opacity(0.38), lineWidth: 1)
        )
    }
}
