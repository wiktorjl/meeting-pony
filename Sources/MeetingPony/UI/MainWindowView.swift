import AppKit
import SwiftUI
import Translation

struct MainWindowView: View {
    @ObservedObject var controller: MeetingController
    @Environment(\.colorScheme) private var colorScheme

    @State private var showSummary = true
    @State private var showCompactSummary = false
    @State private var showSpeakers = false
    @State private var selectedProfileID: UUID?
    @State private var speakerSearch = ""
    @State private var historySearch = ""
    @State private var transcriptTarget: UUID?
    @State private var searchText = ""
    @State private var selectedTag: String? = nil
    @State private var renamingMeetingID: UUID?
    @State private var titleDraft = ""
    @State private var taggingMeetingID: UUID?
    @State private var tagDraft = ""
    @State private var recentlyDeleted: MeetingRecord?
    @State private var toast: ToastMessage?
    @State private var toastDismissTask: Task<Void, Never>?

    private var selectedMeeting: MeetingRecord? { controller.selectedMeeting }

    private var selectedIsLive: Bool {
        selectedMeeting != nil && selectedMeeting?.id == controller.activeMeetingID
    }

    private var filteredMeetings: [MeetingRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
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
            return false
        }
    }

    private var groupedSections: [MeetingDateSection] {
        MeetingDateSection.group(filteredMeetings, activeID: controller.activeMeetingID, paused: controller.phase.isPaused)
    }

    private var visibleProfiles: [RememberedSpeaker] {
        let term = speakerSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return controller.recognition.profiles
            .filter { term.isEmpty || $0.name.localizedStandardContains(term) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 1000
            let history = showSpeakers ? controller.speakerHistory : nil
            let profiles = showSpeakers ? visibleProfiles : []
            let profile = profiles.first { $0.id == selectedProfileID } ?? profiles.first
            NavigationSplitView {
                VStack(spacing: 0) {
                    Picker("Library", selection: $showSpeakers) {
                        Text("Recordings").tag(false)
                        Text("Speakers").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    if let history {
                        SpeakerDirectory(profiles: profiles, history: history, search: $speakerSearch,
                                         selection: $selectedProfileID)
                    } else {
                        sidebar
                    }
                    sidebarFooter
                }
                .navigationSplitViewColumnWidth(min: 228, ideal: 256, max: 340)
            } detail: {
                if let history {
                    SpeakerHistoryView(controller: controller, profile: profile, history: history,
                                       search: $historySearch, openTurn: openTurn)
                        .navigationTitle("Speakers")
                } else {
                    detail(compact: compact)
                }
            }
            .toolbar { toolbar(compact: compact) }
            .onChange(of: profile?.id) { _, id in
                guard let id, id != selectedProfileID else { return }
                selectedProfileID = id
            }
            .onChange(of: selectedProfileID) { _, _ in historySearch = "" }
            .onChange(of: controller.activeMeetingID) { _, id in
                if id != nil { showSpeakers = false }
            }
            .onChange(of: compact) { _, _ in showCompactSummary = false }
            .onChange(of: selectedMeeting?.id) { _, _ in showCompactSummary = false }
        }
        .frame(minWidth: 820, minHeight: 520)
        .translationTask(controller.translationDownloadConfig) { session in
            await controller.handleTranslationTaskSession(session)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !controller.phase.isBusy { controller.refreshSources() }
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
        .onChange(of: controller.allTags) { _, tags in
            if let active = selectedTag,
               !tags.contains(where: { $0.caseInsensitiveCompare(active) == .orderedSame }) {
                selectedTag = nil
            }
        }
    }

    // MARK: - Sidebar

    private func openTurn(meetingID: UUID, segmentID: UUID) {
        searchText = ""
        selectedTag = nil
        controller.selectedMeetingID = meetingID
        transcriptTarget = segmentID
        showSpeakers = false
    }

    private func browseSpeaker(_ id: UUID) {
        speakerSearch = ""
        historySearch = ""
        selectedProfileID = id
        showSpeakers = true
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            if !controller.meetings.isEmpty {
                SidebarSearchField(text: $searchText)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)

                if !controller.allTags.isEmpty {
                    SidebarTagFilterBar(tags: controller.allTags, selectedTag: $selectedTag)
                        .padding(.bottom, 6)
                }
            }

            if controller.meetings.isEmpty {
                sidebarEmptyState
            } else if filteredMeetings.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: selectedTag != nil && searchText.isEmpty ? "tag" : "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text("No matching recordings")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button(selectedTag != nil && !searchText.isEmpty ? "Clear Filters" : (selectedTag != nil ? "Clear Tag Filter" : "Clear Search")) {
                        searchText = ""
                        selectedTag = nil
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List(selection: $controller.selectedMeetingID) {
                    ForEach(groupedSections) { section in
                        Section {
                            ForEach(section.meetings) { meeting in
                                let isLiveRow = meeting.id == controller.activeMeetingID
                                MeetingRow(
                                    meeting: meeting,
                                    isLive: isLiveRow,
                                    isPaused: isLiveRow && controller.phase.isPaused,
                                    isSelected: meeting.id == controller.selectedMeetingID,
                                    onDelete: isLiveRow ? nil : { quickDelete(meeting) }
                                )
                                .tag(meeting.id)
                                .contextMenu { contextMenu(for: meeting) }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    if !isLiveRow {
                                        Button(role: .destructive) {
                                            quickDelete(meeting)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text(section.title)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .textCase(.uppercase)
                                .tracking(0.5)
                        }
                    }
                }
                .listStyle(.sidebar)
                .onDeleteCommand {
                    if let selected = selectedMeeting, selected.id != controller.activeMeetingID {
                        quickDelete(selected)
                    }
                }
            }
        }
    }

    private var sidebarEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No recordings yet")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Press Record to capture a call, or import an audio file.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebarFooter: some View {
        HStack(spacing: 8) {
            Text(showSpeakers ? speakerCountLabel : recordingCountLabel)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .monospacedDigit()

            Spacer()

            Menu {
                Button {
                    controller.importAudioFile()
                } label: {
                    Label("Transcribe Audio File…", systemImage: "doc.badge.plus")
                }
                .disabled(controller.phase.isBusy)

                Button {
                    controller.startLiveDemoCall()
                } label: {
                    Label("Run 3-Speaker Demo", systemImage: "play.circle")
                }
                .disabled(controller.phase.isBusy)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Import audio or run demo call")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(AppTheme.hairline(colorScheme))
                .frame(height: 1)
        }
    }

    private var recordingCountLabel: String {
        let count = controller.meetings.count
        if count == 0 { return "Ready" }
        return count == 1 ? "1 recording" : "\(count) recordings"
    }

    private var speakerCountLabel: String {
        let count = controller.recognition.profiles.count
        return count == 1 ? "1 saved speaker" : "\(count) saved speakers"
    }

    // MARK: - Detail

    @ViewBuilder
    private func detail(compact: Bool) -> some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if let error = controller.errorBanner {
                    ErrorStrip(message: error) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            controller.errorBanner = nil
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let source = controller.recordingCallSource {
                    CallAudioNotice(meters: controller.meters, source: source)
                }

                if let notice = controller.translationPackNotice {
                    TranslationNoticeStrip(
                        message: notice,
                        canDownload: controller.selectedLanguageNeedsTranslationDownload,
                        onDownload: { controller.requestTranslationPackDownload() },
                        onDismiss: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                controller.translationPackNotice = nil
                            }
                        }
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let meeting = selectedMeeting {
                    TranscriptView(
                        controller: controller,
                        meeting: meeting,
                        isLive: selectedIsLive,
                        targetSegmentID: $transcriptTarget,
                        onBrowseSpeaker: browseSpeaker,
                        searchQuery: searchText,
                        activeTagFilter: selectedTag,
                        onSelectTag: { tag in
                            withAnimation(.easeOut(duration: 0.15)) {
                                if selectedTag?.caseInsensitiveCompare(tag) == .orderedSame {
                                    selectedTag = nil
                                } else {
                                    selectedTag = tag
                                }
                            }
                        },
                        onToast: { icon, text in showToast(icon: icon, text: text) }
                    )
                    .inspector(isPresented: Binding(
                        get: { !compact && showSummary },
                        set: { if !compact { showSummary = $0 } }
                    )) {
                        summaryPanel(for: meeting)
                            .inspectorColumnWidth(min: 300, ideal: 360, max: 520)
                    }
                } else {
                    StudioEmptyView(
                        selectedSource: controller.selectedSource,
                        scope: controller.captureScopeDescription,
                        isBusy: controller.phase.isBusy,
                        onRecord: { controller.startLiveConferenceCall() },
                        onImport: { controller.importAudioFile() },
                        onDemo: { controller.startLiveDemoCall() }
                    )
                }
            }

            if let toast {
                ToastPill(
                    toast: toast,
                    onAction: toast.actionTitle != nil ? { undoLastDelete() } : nil
                )
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: toast)
        .animation(.easeOut(duration: 0.2), value: controller.errorBanner != nil)
        .animation(.easeOut(duration: 0.2), value: controller.translationPackNotice != nil)
        .navigationTitle(selectedMeeting?.title ?? "Meeting Pony")
    }

    private func summaryPanel(for meeting: MeetingRecord) -> some View {
        SummaryPanelView(
            controller: controller,
            job: controller.summaryJob,
            qaJob: controller.qaJob,
            liveCaptions: controller.liveCaptions,
            meeting: meeting,
            isLive: selectedIsLive,
            onToast: { icon, text in showToast(icon: icon, text: text) }
        )
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private func toolbar(compact: Bool) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            switch controller.phase {
            case .recording, .paused:
                let paused = controller.phase.isPaused
                RecordingStatusPill(meters: controller.meters, paused: paused)
                Button {
                    controller.togglePause()
                } label: {
                    Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
                        .labelStyle(.titleAndIcon)
                }
                .help(paused ? "Resume recording (⇧⌘P)" : "Pause recording (⇧⌘P)")
                Button {
                    controller.stopRecording()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("Stop")
                            .font(.callout.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.recordingRed)
                .help("Stop recording (⌘R)")

            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Starting…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                if controller.canCancelStart {
                    Button("Cancel") { controller.cancelStart() }
                        .help("Cancel before recording starts (⌘R)")
                }

            case .finalizing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Finalizing…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)

            case .idle:
                sourceMenu
                languageMenu
                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(.white)
                            .frame(width: 7, height: 7)
                        Text("Record")
                            .font(.callout.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.recordingRed)
                .help("Start transcribing \(controller.captureScopeDescription) (⌘R)")
            }

            if !showSpeakers, let meeting = selectedMeeting {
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
                        showToast(icon: "text.alignleft", text: "Copied Transcript")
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
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Copy or export recording")

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if compact { showCompactSummary.toggle() } else { showSummary.toggle() }
                    }
                } label: {
                    Image(systemName: "sparkles")
                        .foregroundStyle((compact ? showCompactSummary : showSummary) ? AppTheme.brandAccent : .primary)
                }
                .popover(isPresented: $showCompactSummary) {
                    summaryPanel(for: meeting)
                        .frame(width: 360, height: 500)
                }
                .accessibilityLabel("Ask & Summary")
                .help("Show or hide Ask & Summary panel")
            }
        }
    }

    private var sourceMenu: some View {
        Menu {
            Picker("Listen To", selection: $controller.selectedSource) {
                ForEach(controller.availableSources) { src in
                    Label(src.isRunning ? src.name : "\(src.name) (not running)", systemImage: src.iconName).tag(src)
                }
            }
            .pickerStyle(.inline)

            if !controller.selectedSource.isMicrophoneOnly {
                Divider()
                Toggle("Also Transcribe My Microphone", isOn: $controller.captureMicrophone)
                if controller.captureMicrophone {
                    Text("Records your mic even when you’re muted in the call.")
                        .font(.caption)
                    Picker("Microphone Picks Up", selection: $controller.micSpeakerMode) {
                        Text("Only Me (Headset)").tag(MicSpeakerMode.onlyYou)
                        Text("Several People (Room)").tag(MicSpeakerMode.recognizeMultiple)
                    }
                }
            }
            Divider()
            ZoomRecordingControls(controller: controller)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: controller.selectedSource.iconName)
                Text(compactSourceName(controller.selectedSource))
                    .lineLimit(1)
                if !controller.selectedSource.isMicrophoneOnly && controller.captureMicrophone {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .help("Choose audio source, microphone options, or automatic Zoom recording")
    }

    private func compactSourceName(_ source: AudioCaptureSource) -> String {
        if source.isMicrophoneOnly { return "Microphone (Room)" }
        return source.name
    }

    private var languageMenu: some View {
        let current = controller.selectedLanguage
        let showArrowEN = !current.isEnglish && controller.liveTranslateToEnglish && current.translationState.canTranslateToEnglish
        return Menu {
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

                if !controller.selectedSource.isMicrophoneOnly && controller.captureMicrophone {
                    Toggle("My Microphone Speaks English", isOn: $controller.micUsesEnglish)
                }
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
        } label: {
            HStack(spacing: 5) {
                Image(systemName: showArrowEN ? "translate" : "globe")
                Text(showArrowEN ? "\(current.shortName) → EN" : current.shortName)
                    .lineLimit(1)
            }
        }
        .help("Choose spoken language and live English translation")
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

    // MARK: - Sidebar Context Menu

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

        Button(role: .destructive) {
            quickDelete(meeting)
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(meeting.id == controller.activeMeetingID)
    }

    // MARK: - Quick Delete & Toast Helpers

    private func quickDelete(_ meeting: MeetingRecord) {
        guard let removed = controller.deleteMeeting(id: meeting.id) else { return }
        recentlyDeleted = removed
        let label = removed.title.count > 26
            ? String(removed.title.prefix(25)) + "…"
            : removed.title
        showToast(icon: "trash", text: "Deleted “\(label)”", actionTitle: "Undo", duration: 5.0)
    }

    private func undoLastDelete() {
        guard let meeting = recentlyDeleted else { return }
        recentlyDeleted = nil
        controller.restoreMeeting(meeting)
        showToast(icon: "arrow.uturn.backward", text: "Restored recording")
    }

    private func showToast(icon: String, text: String, actionTitle: String? = nil, duration: TimeInterval = 1.8) {
        toastDismissTask?.cancel()
        toast = ToastMessage(icon: icon, text: text, actionTitle: actionTitle)
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                toast = nil
                if actionTitle != nil {
                    recentlyDeleted = nil
                }
            }
        }
    }
}

// MARK: - Sidebar Search Field

struct SidebarSearchField: View {
    @Binding var text: String
    var prompt = "Search recordings"
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.tertiary)

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.callout)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Sidebar Tag Filter Bar

private struct SidebarTagFilterBar: View {
    let tags: [String]
    @Binding var selectedTag: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                filterPill(title: "All", color: AppTheme.brandAccent, isSelected: selectedTag == nil) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selectedTag = nil
                    }
                }
                ForEach(tags, id: \.self) { tag in
                    let isSelected = selectedTag?.caseInsensitiveCompare(tag) == .orderedSame
                    filterPill(title: "#\(tag)", color: TagStyle.color(for: tag), isSelected: isSelected) {
                        withAnimation(.easeOut(duration: 0.14)) {
                            selectedTag = isSelected ? nil : tag
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func filterPill(title: String, color: Color, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? color : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    isSelected
                        ? color.opacity(colorScheme == .dark ? 0.20 : 0.12)
                        : AppTheme.cardFill(colorScheme),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isSelected ? color.opacity(0.45) : AppTheme.hairline(colorScheme),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Sidebar Meeting Row

private struct MeetingRow: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let isPaused: Bool
    let isSelected: Bool
    var onDelete: (() -> Void)? = nil

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: meeting.sourceSymbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSelected ? Color.primary : .secondary)
                .frame(width: 30, height: 32)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if isPaused {
                        Image(systemName: "pause.fill").font(.caption2).foregroundStyle(.orange)
                    } else if isLive { PulsingRecordingDot(size: 5) }
                    Text(meeting.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isHovered, let onDelete {
                        Button {
                            onDelete()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Delete recording")
                        .accessibilityLabel("Delete \(meeting.title)")
                    } else if meeting.summary != nil {
                        Image(systemName: "sparkles")
                            .font(.caption2)
                            .help("Has summary")
                    }
                }
                HStack(spacing: 5) {
                    Text(metaText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    SpeakerDotCluster(speakers: meeting.speakers)
                }
                if !meeting.tags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(meeting.tags.prefix(3), id: \.self) { tag in
                            let color = TagStyle.color(for: tag)
                            Text("#\(tag)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(color.opacity(colorScheme == .dark ? 0.92 : 0.85))
                                .lineLimit(1)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(color.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
                        }
                        if meeting.tags.count > 3 {
                            Text("+\(meeting.tags.count - 3)")
                                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.top, 1)
                }
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .help(meeting.title)
    }

    private var metaText: String {
        let timeStr: String
        if Calendar.current.isDateInToday(meeting.createdAt) {
            timeStr = meeting.createdAt.formatted(date: .omitted, time: .shortened)
        } else {
            timeStr = meeting.createdAt.formatted(.dateTime.month(.abbreviated).day())
        }
        if isPaused { return "Paused · \(meeting.formattedDuration)" }
        if isLive {
            return "Transcribing…"
        }
        if meeting.durationSeconds > 0 {
            return "\(timeStr) · \(meeting.formattedDuration)"
        }
        return timeStr
    }
}

// MARK: - Live Toolbar Recording Pill (20 Hz Isolated)

/// Observes only `LiveMeters`, so 20 Hz updates re-render just this compact pill.
private struct RecordingStatusPill: View {
    @ObservedObject var meters: LiveMeters
    let paused: Bool
    private var tint: Color { paused ? .orange : AppTheme.recordingRed }

    var body: some View {
        HStack(spacing: 7) {
            if paused {
                Text("Paused").font(.caption.weight(.semibold))
            } else {
                PulsingRecordingDot(size: 6.5)
                LiveWaveformBars(
                    meters: meters, barCount: 5, maxHeight: 13, barWidth: 2, spacing: 1.8, tint: tint
                )
            }

            Text(Self.format(meters.elapsedSeconds))
                .font(.callout.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(tint.opacity(0.10), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(tint.opacity(0.24), lineWidth: 1)
        )
        .fixedSize()
        .help(paused ? "Recording paused" : "Live recording in progress")
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Studio Ready Empty State

private struct StudioEmptyView: View {
    let selectedSource: AudioCaptureSource
    let scope: String
    let isBusy: Bool
    let onRecord: () -> Void
    let onImport: () -> Void
    let onDemo: () -> Void
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    Image(systemName: "waveform")
                        .font(.system(size: 24, weight: .medium))
                        .accessibilityHidden(true)

                    Text("Start a recording")
                        .font(.system(size: 36, weight: .medium, design: .serif))

                    Label(scope, systemImage: selectedSource.iconName)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.84))

                    Button(action: onRecord) {
                        Label("Record", systemImage: "record.circle")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color(hex: "#412035"))
                            .padding(.horizontal, 17)
                            .padding(.vertical, 8)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .foregroundStyle(.white)
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { RecordingCover() }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { secondaryActions }
                    VStack(alignment: .leading, spacing: 10) { secondaryActions }
                }
                .padding(.horizontal, 4)
            }
            .frame(maxWidth: 620)
            .padding(24)
            .frame(maxWidth: .infinity)
            .disabled(isBusy)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    @ViewBuilder
    private var secondaryActions: some View {
        Button(action: onImport) {
            Label("Import audio…", systemImage: "square.and.arrow.down")
        }
        Button(action: onDemo) {
            Label("Try 3-speaker demo", systemImage: "play.circle")
        }
    }
}

// MARK: - Error Banner

/// A tap without System Audio Recording permission records silence instead of failing, so
/// only the microphone would be transcribed. Say so when no call audio has arrived.
private struct CallAudioNotice: View {
    @ObservedObject var meters: LiveMeters
    let source: AudioCaptureSource
    @State private var dismissed = false

    private var message: String {
        let permission = "Meeting Pony is allowed in System Settings → Privacy & Security → Screen & System Audio Recording. A rebuilt copy may need to be removed from that list and allowed again."
        if source.isZoom {
            return "No Zoom audio yet. If others are speaking, check that Zoom has joined computer audio and that \(permission)"
        }
        let name = source.isAllSystemAudio ? "system audio" : "audio from \(source.name)"
        return "No \(name) yet. If others are speaking, check that \(permission)"
    }

    var body: some View {
        if !dismissed && meters.waitingForRemoteAudio {
            ErrorStrip(message: message) {
                dismissed = true
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
        }
    }
}

private struct ErrorStrip: View {
    let message: String
    let onDismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.10),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
        )
    }
}

private struct TranslationNoticeStrip: View {
    let message: String
    let canDownload: Bool
    let onDownload: () -> Void
    let onDismiss: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "translate")
                .font(.callout)
                .foregroundStyle(AppTheme.brandAccent)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
            if canDownload {
                Button("Download Pack…", action: onDownload)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(AppTheme.brandAccent)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            AppTheme.brandAccent.opacity(colorScheme == .dark ? 0.14 : 0.08),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AppTheme.brandAccent.opacity(0.26), lineWidth: 1)
        )
    }
}
