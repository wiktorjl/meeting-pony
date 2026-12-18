import AppKit
import SwiftUI
import Translation

struct MainWindowView: View {
    @ObservedObject var controller: MeetingController
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("hardwareFinish") private var hardwareFinishRaw = HardwareFinish.system.rawValue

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

    private var hardwareFinish: HardwareFinish {
        HardwareFinish(rawValue: hardwareFinishRaw) ?? .system
    }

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

    /// Maps each recording to its numbered tape bank slot ("00" for active live recording, "01", "02", ... for archive).
    private var slotNumberByID: [UUID: String] {
        var map: [UUID: String] = [:]
        var archiveIndex = 1
        for meeting in controller.meetings {
            if meeting.id == controller.activeMeetingID {
                map[meeting.id] = "00"
            } else {
                map[meeting.id] = String(format: "%02d", archiveIndex)
                archiveIndex += 1
            }
        }
        return map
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
                    HardwareRockerSwitch(
                        selection: $showSpeakers,
                        options: [
                            .init(value: false, label: "TAPES"),
                            .init(value: true, label: "VOICES")
                        ]
                    )
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                    if let history {
                        SpeakerDirectory(profiles: profiles, history: history, search: $speakerSearch,
                                         selection: $selectedProfileID)
                    } else {
                        sidebar
                    }
                    sidebarFooter
                }
                .background(AppTheme.chassisAlt(colorScheme))
                .navigationSplitViewColumnWidth(min: 224, ideal: 252, max: 328)
            } detail: {
                if let history {
                    SpeakerHistoryView(controller: controller, profile: profile, history: history,
                                       search: $historySearch, openTurn: openTurn)
                        .background(AppTheme.chassis(colorScheme))
                        .navigationTitle("VOICES // MP-1")
                } else {
                    detail(compact: compact)
                        .background(AppTheme.chassis(colorScheme))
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

    // MARK: - Sidebar (Memory Bank)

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
        let slots = slotNumberByID
        return VStack(spacing: 0) {
            if !controller.meetings.isEmpty {
                SidebarSearchField(text: $searchText, prompt: "SEARCH BANK…")
                    .padding(.horizontal, 10)
                    .padding(.bottom, 7)

                if !controller.allTags.isEmpty {
                    SidebarTagFilterBar(tags: controller.allTags, selectedTag: $selectedTag)
                        .padding(.bottom, 7)
                }
            }

            Rectangle()
                .fill(AppTheme.hairlineSoft(colorScheme))
                .frame(height: 1)

            if controller.meetings.isEmpty {
                sidebarEmptyState
            } else if filteredMeetings.isEmpty {
                VStack(spacing: 9) {
                    Text("NO MATCH")
                        .font(AppTheme.monoLabel(10.5, weight: .bold))
                        .tracking(1.0)
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                    Text("No tapes match your current filter.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                        .multilineTextAlignment(.center)
                    Button {
                        searchText = ""
                        selectedTag = nil
                    } label: {
                        Text("CLEAR FILTER")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(AppTheme.ink(colorScheme))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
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
                                    slotCode: slots[meeting.id] ?? "--",
                                    isLive: isLiveRow,
                                    isPaused: isLiveRow && controller.phase.isPaused,
                                    isSelected: meeting.id == controller.selectedMeetingID,
                                    onDelete: isLiveRow ? nil : { quickDelete(meeting) }
                                )
                                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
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
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .tracking(1.0)
                                .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                                .padding(.leading, 10)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(AppTheme.chassisAlt(colorScheme))
                .onDeleteCommand {
                    if let selected = selectedMeeting, selected.id != controller.activeMeetingID {
                        quickDelete(selected)
                    }
                }
            }
        }
    }

    private var sidebarEmptyState: some View {
        VStack(spacing: 8) {
            Text("BANK EMPTY")
                .font(AppTheme.monoLabel(10, weight: .bold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.inkTertiary(colorScheme))
            Text("Press REC to capture a call, or import an audio file.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidebarFooter: some View {
        HStack(spacing: 8) {
            Text(showSpeakers ? speakerCountLabel : recordingCountLabel)
                .font(AppTheme.monoLabel(9.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(AppTheme.inkTertiary(colorScheme))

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
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .frame(width: 24, height: 22)
                    .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 1)
                    )
                    .shadow(color: AppTheme.keyShadow(colorScheme), radius: 0, y: 1)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Import audio or run demo call")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(AppTheme.chassisAlt(colorScheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(AppTheme.hairline(colorScheme))
                .frame(height: 1)
        }
    }

    private var recordingCountLabel: String {
        let count = controller.meetings.count
        if count == 0 { return "00 TAPES · READY" }
        return String(format: "%02d %@", count, count == 1 ? "TAPE" : "TAPES")
    }

    private var speakerCountLabel: String {
        let count = controller.recognition.profiles.count
        return String(format: "%02d %@", count, count == 1 ? "VOICE" : "VOICES")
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
                    .padding(.horizontal, 18)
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
                    .padding(.horizontal, 18)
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
                            .inspectorColumnWidth(min: 296, ideal: 348, max: 500)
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
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: toast)
        .animation(.easeOut(duration: 0.2), value: controller.errorBanner != nil)
        .animation(.easeOut(duration: 0.2), value: controller.translationPackNotice != nil)
        .navigationTitle(selectedMeeting?.title ?? "MEETING PONY // MP-1")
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
        .background(AppTheme.chassisAlt(colorScheme))
    }

    // MARK: - Toolbar (Hardware Patch & Transport Deck)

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
                    HStack(spacing: 5) {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(paused ? "RESUME" : "PAUSE")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .tracking(0.5)
                    }
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .help(paused ? "Resume recording (⇧⌘P)" : "Pause recording (⇧⌘P)")

                Button {
                    controller.stopRecording()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text("STOP")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .help("Stop recording (⌘R)")

            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("ARMING…")
                        .font(AppTheme.monoLabel(10, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                }
                .padding(.horizontal, 8)
                if controller.canCancelStart {
                    Button {
                        controller.cancelStart()
                    } label: {
                        Text("CANCEL")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .foregroundStyle(AppTheme.ink(colorScheme))
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .help("Cancel before recording starts (⌘R)")
                }

            case .finalizing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("WRITING TAPE…")
                        .font(AppTheme.monoLabel(10, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                }
                .padding(.horizontal, 8)

            case .idle:
                sourceMenu

                if !controller.selectedSource.isMicrophoneOnly {
                    Button {
                        controller.captureMicrophone.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            HardwareLED(color: AppTheme.encoderMint, isOn: controller.captureMicrophone, size: 5)
                            Text("MIC")
                                .font(AppTheme.monoLabel(10, weight: .bold))
                                .tracking(0.5)
                        }
                        .foregroundStyle(AppTheme.ink(colorScheme))
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .help(controller.captureMicrophone
                          ? "Local microphone ON (records even when muted in call)"
                          : "Enable local microphone capture")
                }

                Button {
                    controller.autoRecordZoom.toggle()
                } label: {
                    HStack(spacing: 5) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: controller.autoRecordZoom, size: 5)
                        Text("AUTO")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .tracking(0.5)
                    }
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .help(controller.autoRecordZoom
                      ? "Automatically recording Zoom calls (click to turn off)"
                      : "Arm automatic Zoom call recording")

                languageMenu

                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(.white)
                            .frame(width: 6.5, height: 6.5)
                        Text("REC")
                            .font(AppTheme.monoLabel(10.5, weight: .bold))
                            .tracking(0.7)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .help("Start transcribing \(controller.captureScopeDescription) (⌘R)")
            }

            finishMenu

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
                    Text("EXP")
                        .font(AppTheme.monoLabel(10, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(AppTheme.ink(colorScheme))
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 1)
                        )
                        .shadow(color: AppTheme.keyShadow(colorScheme), radius: 0, y: 1)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Copy or export recording")

                let inspectorOpen = compact ? showCompactSummary : showSummary
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if compact { showCompactSummary.toggle() } else { showSummary.toggle() }
                    }
                } label: {
                    HStack(spacing: 5) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: inspectorOpen, size: 5)
                        Text("CO-PROC")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.5)
                    }
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .popover(isPresented: $showCompactSummary) {
                    summaryPanel(for: meeting)
                        .frame(width: 360, height: 500)
                }
                .accessibilityLabel("Ask & Summary")
                .help("Show or hide Co-Processor (Ask & Summary)")
            }
        }
    }

    private var finishMenu: some View {
        Menu {
            Picker("Hardware Finish", selection: $hardwareFinishRaw) {
                ForEach(HardwareFinish.allCases) { finish in
                    Text(finish.label).tag(finish.rawValue)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(colorScheme == .dark ? Color(hex: "#141416") : Color(hex: "#ECECE8"))
                    .frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(AppTheme.inkSecondary(colorScheme), lineWidth: 1))
                Text(hardwareFinish.shortCode)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.5)
            }
            .foregroundStyle(AppTheme.ink(colorScheme))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 1)
            )
            .shadow(color: AppTheme.keyShadow(colorScheme), radius: 0, y: 1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch hardware finish: Field Aluminum (Light) / OP-XY Stealth (Dark) (⇧⌘T)")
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
                HardwareLED(color: AppTheme.encoderBlue, isOn: true, size: 5)
                Text("IN: \(compactSourceName(controller.selectedSource).uppercased())")
                    .font(AppTheme.monoLabel(10, weight: .bold))
                    .tracking(0.5)
                    .lineLimit(1)
            }
            .foregroundStyle(AppTheme.ink(colorScheme))
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 1)
            )
            .shadow(color: AppTheme.keyShadow(colorScheme), radius: 0, y: 1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose audio source, microphone options, or automatic Zoom recording")
    }

    private func compactSourceName(_ source: AudioCaptureSource) -> String {
        if source.isMicrophoneOnly { return "Mic (Room)" }
        if source.isAllSystemAudio { return "System" }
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
            Text(showArrowEN ? "\(current.shortName.uppercased())→EN" : current.shortName.uppercased())
                .font(AppTheme.monoLabel(10, weight: .bold))
                .tracking(0.5)
                .lineLimit(1)
                .foregroundStyle(AppTheme.ink(colorScheme))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 1)
                )
                .shadow(color: AppTheme.keyShadow(colorScheme), radius: 0, y: 1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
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
        showToast(icon: "arrow.uturn.backward", text: "Restored tape")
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

// MARK: - Sidebar Search Field (Recessed Hardware Well)

struct SidebarSearchField: View {
    @Binding var text: String
    var prompt = "SEARCH BANK…"
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AppTheme.inkTertiary(colorScheme))

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(AppTheme.monoLabel(10.5, weight: .medium))
                .foregroundStyle(AppTheme.ink(colorScheme))

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Sidebar Tag Filter Bar (Dymo Embossed Labels)

private struct SidebarTagFilterBar: View {
    let tags: [String]
    @Binding var selectedTag: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                dymoButton(title: "ALL", isSelected: selectedTag == nil) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selectedTag = nil
                    }
                }
                ForEach(tags, id: \.self) { tag in
                    let isSelected = selectedTag?.caseInsensitiveCompare(tag) == .orderedSame
                    dymoButton(title: "#\(tag.uppercased())", isSelected: isSelected) {
                        withAnimation(.easeOut(duration: 0.14)) {
                            selectedTag = isSelected ? nil : tag
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
        }
    }

    private func dymoButton(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppTheme.monoLabel(9, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(isSelected ? AppTheme.dymoActiveFg(colorScheme) : AppTheme.inkSecondary(colorScheme))
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    isSelected ? AppTheme.dymoActiveBg(colorScheme) : AppTheme.keyFill(colorScheme),
                    in: RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .strokeBorder(isSelected ? AppTheme.dymoActiveBg(colorScheme) : AppTheme.hairline(colorScheme), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Sidebar Memory Slot Row

private struct MeetingRow: View {
    let meeting: MeetingRecord
    let slotCode: String
    let isLive: Bool
    let isPaused: Bool
    let isSelected: Bool
    var onDelete: (() -> Void)? = nil

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(slotCode)
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(isSelected ? AppTheme.signalOrange : AppTheme.inkTertiary(colorScheme))

                if isPaused {
                    HStack(spacing: 3) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 4.5)
                        Text("PAUSE")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.ledAmber)
                    }
                } else if isLive {
                    HStack(spacing: 3) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 4.5, pulsing: true)
                        Text("REC")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                    }
                }

                Spacer(minLength: 4)

                if isHovered, let onDelete {
                    Button {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            .frame(width: 18, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Delete recording")
                    .accessibilityLabel("Delete \(meeting.title)")
                } else if meeting.durationSeconds > 0 && !isLive {
                    Text(meeting.formattedDuration)
                        .font(AppTheme.monoLabel(9, weight: .semibold))
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                } else if meeting.summary != nil {
                    Text("DIGEST")
                        .font(AppTheme.monoLabel(7.5, weight: .bold))
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                }
            }

            Text(meeting.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AppTheme.ink(colorScheme))
                .lineLimit(1)

            HStack(spacing: 5) {
                Text(metaText)
                    .font(AppTheme.monoLabel(9, weight: .medium))
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                SpeakerDotCluster(speakers: meeting.speakers)
            }

            if !meeting.tags.isEmpty {
                HStack(spacing: 4) {
                    ForEach(meeting.tags.prefix(3), id: \.self) { tag in
                        Text("#\(tag.uppercased())")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 2))
                            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 0.75))
                    }
                    if meeting.tags.count > 3 {
                        Text("+\(meeting.tags.count - 3)")
                            .font(AppTheme.monoLabel(8, weight: .semibold))
                            .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected
                ? AppTheme.selectedRowFill(colorScheme)
                : (isHovered ? AppTheme.keyFill(colorScheme).opacity(0.6) : Color.clear)
        )
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle()
                    .fill(AppTheme.signalOrange)
                    .frame(width: 3)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppTheme.hairlineSoft(colorScheme))
                .frame(height: 1)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .help(meeting.title)
    }

    private var metaText: String {
        let timeStr: String
        if Calendar.current.isDateInToday(meeting.createdAt) {
            timeStr = meeting.createdAt.formatted(date: .omitted, time: .shortened).uppercased()
        } else {
            timeStr = meeting.createdAt.formatted(.dateTime.month(.abbreviated).day()).uppercased()
        }
        if isPaused { return "PAUSED · \(meeting.formattedDuration)" }
        if isLive { return "LIVE · \(meeting.sourceName.uppercased())" }
        if meeting.summary != nil { return "\(timeStr) · DIGEST" }
        return timeStr
    }
}

// MARK: - Live Toolbar OLED Recording Counter (20 Hz Isolated)

/// Observes only `LiveMeters`, so 20 Hz updates re-render just this recessed OLED counter.
private struct RecordingStatusPill: View {
    @ObservedObject var meters: LiveMeters
    let paused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 7) {
            HardwareLED(
                color: paused ? AppTheme.ledAmber : AppTheme.signalOrange,
                isOn: true,
                size: 5.5,
                pulsing: !paused
            )
            if !paused {
                LiveWaveformBars(
                    meters: meters, barCount: 5, maxHeight: 11, barWidth: 2, spacing: 1.5, tint: AppTheme.signalOrange
                )
            }
            Text(Self.format(meters.elapsedSeconds))
                .font(AppTheme.monoLabel(10.5, weight: .bold))
                .foregroundStyle(AppTheme.oledInk)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(AppTheme.oledBg(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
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

// MARK: - Studio Ready Empty State (Swiss-Grid Hardware Manual)

private struct StudioEmptyView: View {
    let selectedSource: AudioCaptureSource
    let scope: String
    let isBusy: Bool
    let onRecord: () -> Void
    let onImport: () -> Void
    let onDemo: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Recessed OLED Hero Deck
                HStack(alignment: .center, spacing: 18) {
                    TP7TapeReelView(isSpinning: false, size: 78)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("MEETING PONY // MP-1 FIELD RECORDER")
                                .font(AppTheme.monoLabel(9.5, weight: .bold))
                                .tracking(1.0)
                                .foregroundStyle(AppTheme.oledDim)
                            Spacer()
                            VectorPonyMascot(isTrotting: false)
                        }

                        Text("Ready to record")
                            .font(.system(size: 26, weight: .semibold))
                            .tracking(-0.4)
                            .foregroundStyle(AppTheme.oledInk)

                        HStack(spacing: 6) {
                            HardwareLED(color: AppTheme.encoderBlue, isOn: true, size: 5)
                            Text("PATCH: \(scope.uppercased())")
                                .font(AppTheme.monoLabel(10, weight: .medium))
                                .foregroundStyle(AppTheme.oledDim)
                                .lineLimit(1)
                        }

                        Button(action: onRecord) {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(.white)
                                    .frame(width: 7, height: 7)
                                Text("START RECORDING  ⌘R")
                                    .font(AppTheme.monoLabel(10.5, weight: .bold))
                                    .tracking(0.6)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                        .padding(.top, 2)
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.oledBg(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
                )

                // 3-Step Signal Chain Schematic
                VStack(alignment: .leading, spacing: 8) {
                    Text("SIGNAL CHAIN // QUICK START")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(1.0)
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))

                    HStack(spacing: 8) {
                        schematicStep(num: "STEP 01", title: "PATCH INPUT", detail: "Select Zoom, Meet, System or Mic")
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                        schematicStep(num: "STEP 02", title: "PRESS REC", detail: "Live transcription + diarization")
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                        schematicStep(num: "STEP 03", title: "CO-PROC", detail: "Local Q&A + 6-pad summaries")
                    }
                }
                .padding(14)
                .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                )

                // Secondary Hardware Keys
                HStack(spacing: 10) {
                    Button(action: onImport) {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 11, weight: .semibold))
                            Text("IMPORT AUDIO FILE…")
                                .font(AppTheme.monoLabel(10, weight: .bold))
                                .tracking(0.5)
                        }
                        .foregroundStyle(AppTheme.ink(colorScheme))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())

                    Button(action: onDemo) {
                        HStack(spacing: 6) {
                            HardwareLED(color: AppTheme.encoderMint, isOn: true, size: 5)
                            Text("RUN 3-SPEAKER DEMO")
                                .font(AppTheme.monoLabel(10, weight: .bold))
                                .tracking(0.5)
                        }
                        .foregroundStyle(AppTheme.ink(colorScheme))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                }
            }
            .frame(maxWidth: 640)
            .padding(24)
            .frame(maxWidth: .infinity)
            .disabled(isBusy)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func schematicStep(num: String, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(num)
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(AppTheme.inkTertiary(colorScheme))
            Text(title)
                .font(AppTheme.monoLabel(10, weight: .bold))
                .foregroundStyle(AppTheme.ink(colorScheme))
            Text(detail)
                .font(.caption2)
                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                .lineLimit(2)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Error & Translation Hardware Alert Strips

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
            .padding(.horizontal, 18)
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
            HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 6)
            Text("WARN")
                .font(AppTheme.monoLabel(9, weight: .bold))
                .foregroundStyle(AppTheme.ledAmber)
            Text(message)
                .font(.callout)
                .foregroundStyle(AppTheme.ink(colorScheme))
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            AppTheme.ledAmber.opacity(colorScheme == .dark ? 0.14 : 0.12),
            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.ledAmber.opacity(0.45), lineWidth: 1)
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
            HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 6)
            Text("TRNS")
                .font(AppTheme.monoLabel(9, weight: .bold))
                .foregroundStyle(AppTheme.signalOrange)
            Text(message)
                .font(.callout)
                .foregroundStyle(AppTheme.ink(colorScheme))
                .lineLimit(2)
            Spacer()
            if canDownload {
                Button(action: onDownload) {
                    Text("DOWNLOAD PACK…")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            AppTheme.signalOrange.opacity(colorScheme == .dark ? 0.14 : 0.09),
            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.signalOrange.opacity(0.38), lineWidth: 1)
        )
    }
}
