import AppKit
import SwiftUI
import Translation

enum DeckDetailTab: String, CaseIterable, Identifiable {
    case transcript
    case summary
    case ask

    var id: String { rawValue }

    var label: String {
        switch self {
        case .transcript: return "TRANSCRIPT"
        case .summary: return "SUMMARY"
        case .ask: return "ASK"
        }
    }
}

struct MainWindowView: View {
    @ObservedObject var controller: MeetingController
    @AppStorage("deckCompactMode") private var isCompactMode = false
    @AppStorage("deckFloatOnTop") private var floatOnTop = false

    @State private var detailTab: DeckDetailTab = .transcript
    @State private var showVoices = false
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

    // Mini-mode inline Quick Ask state
    @State private var miniQuestionDraft = ""
    @State private var showMiniAnswerCard = false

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
        ZStack(alignment: .bottom) {
            AppTheme.windowBackdrop
                .ignoresSafeArea()

            if isCompactMode {
                compactCallStack
                    .padding(6)
            } else {
                expandedReviewDeck
                    .padding(5)
            }

            if let toast {
                ToastPill(
                    toast: toast,
                    onAction: toast.actionTitle != nil ? { undoLastDelete() } : nil
                )
                .padding(.bottom, isCompactMode ? 52 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(20)
            }
        }
        .background(DeckWindowAccessor(isCompactMode: isCompactMode, floatOnTop: floatOnTop))
        .animation(.spring(response: 0.25, dampingFraction: 0.86), value: toast)
        .animation(.easeOut(duration: 0.18), value: controller.errorBanner != nil)
        .animation(.easeOut(duration: 0.18), value: controller.translationPackNotice != nil)
        .translationTask(controller.translationDownloadConfig) { session in
            await controller.handleTranslationTaskSession(session)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !controller.phase.isBusy { controller.refreshSources() }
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

    // MARK: - MODE A: COMPACT CALL MODE (3-Module Winamp Stack)

    private var compactCallStack: some View {
        VStack(spacing: 5) {
            // MODULE 1: Head Deck (Title Strip + Recessed OLED + Transport Keys)
            DeckModule(cornerRadius: 7) {
                VStack(spacing: 0) {
                    windowTitleStrip(
                        title: "MEETING PONY",
                        isCompact: true
                    )

                    CompactHeadOLED(
                        controller: controller,
                        meters: controller.meters,
                        meeting: selectedMeeting,
                        isLive: selectedIsLive
                    )
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .padding(.bottom, 7)

                    compactTransportStrip
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                }
            }

            // MODULE 2: Live Transcript Stream
            DeckModule(cornerRadius: 7) {
                VStack(spacing: 0) {
                    DeckModuleHeader(
                        title: compactStreamTitle,
                        height: 22
                    ) {
                        EmptyView()
                    } trailing: {
                        HStack(spacing: 6) {
                            if selectedIsLive && !controller.phase.isPaused {
                                Text("LIVE")
                                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                                    .foregroundStyle(AppTheme.ledMint)
                            } else if selectedIsLive && controller.phase.isPaused {
                                Text("PAUSED")
                                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                                    .foregroundStyle(AppTheme.ledAmber)
                            } else if let meeting = selectedMeeting {
                                Text(meeting.durationSeconds > 0 ? meeting.formattedDuration : "READY")
                                    .font(AppTheme.monoLabel(8.5, weight: .semibold))
                                    .foregroundStyle(AppTheme.inkTertiary)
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
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(AppTheme.inkSecondary)
                                }
                                .menuStyle(.button)
                                .buttonStyle(.plain)
                                .menuIndicator(.hidden)
                                .help("Switch recording")
                            }
                        }
                    }

                    alertBanners(compact: true)

                    if let meeting = selectedMeeting {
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
                DeckModule(cornerRadius: 7) {
                    CompactQuickAskModule(
                        controller: controller,
                        qaJob: controller.qaJob,
                        liveCaptions: controller.liveCaptions,
                        meeting: meeting,
                        isLive: selectedIsLive && !controller.phase.isPaused,
                        questionDraft: $miniQuestionDraft,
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

    private var compactStreamTitle: String {
        if selectedIsLive { return "LIVE TRANSCRIPT" }
        if let meeting = selectedMeeting {
            return meeting.title.uppercased()
        }
        return "READY"
    }

    @ViewBuilder
    private var compactTransportStrip: some View {
        HStack(spacing: 5) {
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
                .help("Stop recording (⌘R)")

                Button {
                    controller.togglePause()
                } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.ink)
                        .frame(width: 28, height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .help(paused ? "Resume recording (⇧⌘P)" : "Pause recording (⇧⌘P)")

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    HardwareLED(color: paused ? AppTheme.ledAmber : AppTheme.ledMint, isOn: true, size: 5)
                    Text(controller.captureMicrophone || controller.selectedSource.isMicrophoneOnly ? "MIC" : "CALL")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.ledMint)
                }
                .padding(.horizontal, 8)
                .frame(height: 25)
                .recessedWell(cornerRadius: 4)

            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("STARTING…")
                        .font(AppTheme.monoLabel(9.5, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                Spacer()
                if controller.canCancelStart {
                    Button {
                        controller.cancelStart()
                    } label: {
                        Text("CANCEL")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 9)
                            .frame(height: 25)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                }

            case .finalizing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("SAVING…")
                        .font(AppTheme.monoLabel(9.5, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                Spacer()

            case .idle:
                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    HStack(spacing: 5) {
                        Circle().fill(.white).frame(width: 6, height: 6)
                        Text("REC")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.6)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .help("Start recording \(controller.captureScopeDescription) (⌘R)")

                compactSourceMenu

                Spacer(minLength: 4)

                if !controller.selectedSource.isMicrophoneOnly {
                    micToggleButton(height: 25)
                }
            }
        }
    }

    // MARK: - MODE B: EXPANDED REVIEW MODE (Cohesive 2-Pane Hardware Deck)

    private var expandedReviewDeck: some View {
        let history = showVoices ? controller.speakerHistory : nil
        let profiles = showVoices ? visibleProfiles : []
        let profile = profiles.first { $0.id == selectedProfileID } ?? profiles.first

        return DeckModule(cornerRadius: 8) {
            VStack(spacing: 0) {
                windowTitleStrip(
                    title: expandedWindowTitle,
                    isCompact: false
                )

                expandedControlDeck

                Rectangle()
                    .fill(AppTheme.seam)
                    .frame(height: 1)

                // Clean 2-Pane Body (Left Archive/Voices Rail + Right Full-Width Main Well)
                HStack(spacing: 0) {
                    leftRail(history: history, profiles: profiles)
                        .frame(width: 224)

                    Rectangle()
                        .fill(AppTheme.hairline)
                        .frame(width: 1)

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

    private var expandedWindowTitle: String {
        if showVoices { return "SAVED VOICES" }
        if let meeting = selectedMeeting {
            let dur = meeting.durationSeconds > 0 ? " · \(meeting.formattedDuration)" : ""
            return "\(meeting.title.uppercased())\(dur)"
        }
        return "MEETING PONY"
    }

    private var expandedControlDeck: some View {
        HStack(spacing: 8) {
            // Left: Transport + Input Controls
            switch controller.phase {
            case .recording, .paused:
                let paused = controller.phase.isPaused
                ExpandedLiveOLED(meters: controller.meters, paused: paused)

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
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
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
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .help(paused ? "Resume recording (⇧⌘P)" : "Pause recording (⇧⌘P)")

            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("STARTING…")
                        .font(AppTheme.monoLabel(9.5, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .recessedWell(cornerRadius: 4)

                if controller.canCancelStart {
                    Button {
                        controller.cancelStart()
                    } label: {
                        Text("CANCEL")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .help("Cancel before recording starts (⌘R)")
                }

            case .finalizing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("SAVING…")
                        .font(AppTheme.monoLabel(9.5, weight: .semibold))
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .recessedWell(cornerRadius: 4)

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
                    .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .help("Start recording \(controller.captureScopeDescription) (⌘R)")

                sourceMenu

                if !controller.selectedSource.isMicrophoneOnly {
                    micToggleButton(height: 26)
                }

                languageMenu
            }

            Spacer(minLength: 8)

            // Right: Mode Switcher (TRANSCRIPT / SUMMARY / ASK) + Export
            if !showVoices, let meeting = selectedMeeting {
                HStack(spacing: 4) {
                    modeSwitchButton(.transcript, badge: nil)
                    modeSwitchButton(.summary, badge: meeting.summary != nil ? "•" : nil)
                    modeSwitchButton(.ask, badge: meeting.qaHistory.isEmpty ? nil : "\(meeting.qaHistory.count)")
                }

                exportMenu(for: meeting)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(Color(hex: "#23262E"))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
        }
    }

    private func modeSwitchButton(_ tab: DeckDetailTab, badge: String?) -> some View {
        let isActive = detailTab == tab
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                detailTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Text(tab.label)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.5)
                if let badge {
                    Text(badge)
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(isActive ? AppTheme.signalOrange : AppTheme.inkTertiary)
                }
            }
            .foregroundStyle(isActive ? Color(hex: "#FF9957") : AppTheme.inkSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isActive ? .active : .standard))
    }

    // MARK: - Window Title Strip (Brushed Steel Winamp Header)

    private func windowTitleStrip(title: String, isCompact: Bool) -> some View {
        HStack(spacing: 8) {
            // Leave crisp clearance for native macOS traffic lights
            Spacer()
                .frame(width: 66)

            Spacer(minLength: 4)

            Text(title)
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .tracking(1.1)
                .foregroundStyle(Color(hex: "#B5BDCB"))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                Button {
                    floatOnTop.toggle()
                } label: {
                    HStack(spacing: 3) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: floatOnTop, size: 4.5)
                        if !isCompact {
                            Text("PIN")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .tracking(0.5)
                        }
                    }
                    .foregroundStyle(floatOnTop ? AppTheme.signalOrange : AppTheme.inkTertiary)
                    .padding(.horizontal, 5)
                    .frame(height: 18)
                }
                .buttonStyle(.plain)
                .help(floatOnTop ? "Unpin window from floating on top" : "Float window above other apps")

                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isCompactMode.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isCompact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(isCompact ? "FULL" : "MINI")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .tracking(0.5)
                    }
                    .foregroundStyle(AppTheme.signalOrange)
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(AppTheme.signalOrange.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(AppTheme.signalOrange.opacity(0.35), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .help(isCompact ? "Expand to full review mode (⇧⌘M)" : "Switch to compact call deck (⇧⌘M)")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(
            LinearGradient(
                colors: [AppTheme.moduleBarTop, AppTheme.moduleBarBottom],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.12)).frame(height: 1)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.seam).frame(height: 1)
        }
    }

    // MARK: - Left Archive & Voices Rail (Expanded Mode)

    private func leftRail(history: SpeakerHistory?, profiles: [RememberedSpeaker]) -> some View {
        VStack(spacing: 0) {
            // Compact CALLS | VOICES rail header + Import menu
            HStack(spacing: 6) {
                Button {
                    showVoices = false
                } label: {
                    Text("CALLS")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(!showVoices ? AppTheme.ink : AppTheme.inkTertiary)
                }
                .buttonStyle(.plain)

                Text("·")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)

                Button {
                    showVoices = true
                } label: {
                    Text("VOICES")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(showVoices ? AppTheme.ink : AppTheme.inkTertiary)
                }
                .buttonStyle(.plain)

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
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .frame(width: 20, height: 18)
                }
                .menuStyle(.button)
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Import audio file or run demo call")
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color(hex: "#191C22"))
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
            }

            if let history {
                SpeakerDirectory(
                    profiles: profiles,
                    history: history,
                    search: $speakerSearch,
                    selection: $selectedProfileID
                )
            } else {
                callsSidebar
            }
        }
        .background(AppTheme.surfaceRail)
    }

    private var callsSidebar: some View {
        VStack(spacing: 0) {
            if !controller.meetings.isEmpty {
                SidebarSearchField(text: $searchText, prompt: "Search calls…")
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                if !controller.allTags.isEmpty {
                    SidebarTagFilterBar(tags: controller.allTags, selectedTag: $selectedTag)
                        .padding(.bottom, 6)
                }
            }

            if controller.meetings.isEmpty {
                VStack(spacing: 6) {
                    Text("NO CALLS YET")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .tracking(0.9)
                        .foregroundStyle(AppTheme.inkTertiary)
                    Text("Press REC or click + to import audio.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredMeetings.isEmpty {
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
                            .font(AppTheme.monoLabel(9, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(groupedSections) { section in
                            Text(section.title)
                                .font(AppTheme.monoLabel(8, weight: .bold))
                                .tracking(0.9)
                                .foregroundStyle(AppTheme.inkTertiary)
                                .padding(.horizontal, 10)
                                .padding(.top, 8)
                                .padding(.bottom, 3)

                            ForEach(section.meetings) { meeting in
                                let isLiveRow = meeting.id == controller.activeMeetingID
                                MeetingRow(
                                    meeting: meeting,
                                    isLive: isLiveRow,
                                    isPaused: isLiveRow && controller.phase.isPaused,
                                    isSelected: meeting.id == controller.selectedMeetingID,
                                    onSelect: {
                                        controller.selectedMeetingID = meeting.id
                                    },
                                    onDelete: isLiveRow ? nil : { quickDelete(meeting) }
                                )
                                .contextMenu { contextMenu(for: meeting) }
                            }
                        }
                    }
                    .padding(.bottom, 10)
                }
            }

            // Quiet footer status
            HStack {
                Text(controller.meetings.isEmpty ? "Ready" : "\(controller.meetings.count) \(controller.meetings.count == 1 ? "call" : "calls")")
                    .font(AppTheme.monoLabel(9, weight: .medium))
                    .foregroundStyle(AppTheme.inkTertiary)
                Spacer()
                if controller.autoRecordZoom {
                    HStack(spacing: 4) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 4.5)
                        Text("AUTO ZOOM")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .foregroundStyle(AppTheme.ledAmber)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(hex: "#15181E"))
            .overlay(alignment: .top) {
                Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
            }
        }
    }

    // MARK: - Right Workspace (Expanded Mode)

    @ViewBuilder
    private func rightWorkspace(history: SpeakerHistory?, profile: RememberedSpeaker?) -> some View {
        VStack(spacing: 0) {
            alertBanners(compact: false)

            if let history {
                SpeakerHistoryView(
                    controller: controller,
                    profile: profile,
                    history: history,
                    search: $historySearch,
                    openTurn: openTurn
                )
            } else if let meeting = selectedMeeting {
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
                            onToast: { icon, text in showToast(icon: icon, text: text) }
                        )

                        // Slim docked quick-ask bar at bottom of transcript (submitting opens Ask tab)
                        ExpandedQuickAskDock(
                            isLive: selectedIsLive && !controller.phase.isPaused,
                            hasContent: !meeting.segments.isEmpty || (selectedIsLive && !controller.liveCaptions.items.isEmpty),
                            onSubmitQuestion: { question in
                                detailTab = .ask
                                controller.askQuestion(meetingID: meeting.id, question: question)
                            }
                        )
                    }
                case .summary:
                    SummaryPanelView(
                        controller: controller,
                        job: controller.summaryJob,
                        qaJob: controller.qaJob,
                        liveCaptions: controller.liveCaptions,
                        meeting: meeting,
                        isLive: selectedIsLive,
                        mode: .summary,
                        onToast: { icon, text in showToast(icon: icon, text: text) }
                    )
                case .ask:
                    SummaryPanelView(
                        controller: controller,
                        job: controller.summaryJob,
                        qaJob: controller.qaJob,
                        liveCaptions: controller.liveCaptions,
                        meeting: meeting,
                        isLive: selectedIsLive,
                        mode: .ask,
                        onToast: { icon, text in showToast(icon: icon, text: text) }
                    )
                }
            } else {
                StudioEmptyView(
                    scope: controller.captureScopeDescription,
                    isBusy: controller.phase.isBusy,
                    onRecord: { controller.startLiveConferenceCall() },
                    onImport: { controller.importAudioFile() },
                    onDemo: { controller.startLiveDemoCall() }
                )
            }
        }
        .background(AppTheme.surfacePrimary)
    }

    // MARK: - Shared Hardware Menus & Buttons

    private func micToggleButton(height: CGFloat) -> some View {
        Button {
            controller.captureMicrophone.toggle()
        } label: {
            HStack(spacing: 5) {
                HardwareLED(color: AppTheme.ledMint, isOn: controller.captureMicrophone, size: 5)
                Text("MIC")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.5)
            }
            .foregroundStyle(controller.captureMicrophone ? AppTheme.ledMint : AppTheme.inkSecondary)
            .padding(.horizontal, 8)
            .frame(height: height)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: controller.captureMicrophone ? .activeMint : .standard))
        .help(controller.captureMicrophone
              ? "Local microphone ON (records even when muted in call)"
              : "Enable local microphone capture")
    }

    private var sourceMenu: some View {
        Menu {
            sourceMenuItems
        } label: {
            HStack(spacing: 5) {
                HardwareLED(color: AppTheme.ledBlue, isOn: true, size: 5)
                Text(compactSourceLabel)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.3)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 9)
            .frame(height: 26)
        }
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose audio source, microphone mode, or automatic Zoom recording")
    }

    private var compactSourceMenu: some View {
        Menu {
            sourceMenuItems
            Divider()
            Menu("Language (\(controller.selectedLanguage.shortName))") {
                languageMenuItems
            }
            Divider()
            Button("Transcribe Audio File…") { controller.importAudioFile() }
                .disabled(controller.phase.isBusy)
            Button("Run 3-Speaker Demo") { controller.startLiveDemoCall() }
                .disabled(controller.phase.isBusy)
        } label: {
            HStack(spacing: 4) {
                Text(compactSourceName(controller.selectedSource))
                    .font(AppTheme.monoLabel(9.5, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: 25)
        }
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose audio source, language, or import file")
    }

    @ViewBuilder
    private var sourceMenuItems: some View {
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
    }

    private var compactSourceLabel: String {
        let base = compactSourceName(controller.selectedSource)
        if !controller.selectedSource.isMicrophoneOnly && controller.captureMicrophone {
            return "\(base) + Mic"
        }
        return base
    }

    private func compactSourceName(_ source: AudioCaptureSource) -> String {
        if source.isMicrophoneOnly { return "Mic" }
        if source.isAllSystemAudio { return "System" }
        return source.name
    }

    private func compactLanguageCode(_ lang: SupportedSpeechLanguage) -> String {
        let base = Locale(identifier: lang.id).language.languageCode?.identifier.uppercased()
        if let base, !base.isEmpty { return base }
        return String(lang.shortName.prefix(2)).uppercased()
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
            .frame(height: 26)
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
            .frame(height: 26)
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
        if let error = controller.errorBanner {
            ErrorStrip(message: error) {
                withAnimation(.easeOut(duration: 0.18)) {
                    controller.errorBanner = nil
                }
            }
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }

        if let source = controller.recordingCallSource {
            CallAudioNotice(meters: controller.meters, source: source, horizontalPadding: pad)
        }

        if let notice = controller.translationPackNotice {
            TranslationNoticeStrip(
                message: notice,
                canDownload: controller.selectedLanguageNeedsTranslationDownload,
                onDownload: { controller.requestTranslationPackDownload() },
                onDismiss: {
                    withAnimation(.easeOut(duration: 0.18)) {
                        controller.translationPackNotice = nil
                    }
                }
            )
            .padding(.horizontal, pad)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: - Actions & Navigation Helpers

    private func openTurn(meetingID: UUID, segmentID: UUID) {
        searchText = ""
        selectedTag = nil
        controller.selectedMeetingID = meetingID
        transcriptTarget = segmentID
        showVoices = false
        detailTab = .transcript
    }

    private func browseSpeaker(_ id: UUID) {
        speakerSearch = ""
        historySearch = ""
        selectedProfileID = id
        showVoices = true
    }

    private func toggleTagFilter(_ tag: String) {
        withAnimation(.easeOut(duration: 0.15)) {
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

        Button(role: .destructive) {
            quickDelete(meeting)
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(meeting.id == controller.activeMeetingID)
    }

    private func quickDelete(_ meeting: MeetingRecord) {
        guard let removed = controller.deleteMeeting(id: meeting.id) else { return }
        recentlyDeleted = removed
        let label = removed.title.count > 24
            ? String(removed.title.prefix(23)) + "…"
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

// MARK: - Compact Head Deck Recessed OLED (20 Hz Isolated)

private struct CompactHeadOLED: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var meters: LiveMeters
    let meeting: MeetingRecord?
    let isLive: Bool

    private var paused: Bool { isLive && controller.phase.isPaused }

    private var clockText: String {
        if isLive {
            return meters.elapsedSeconds.deckClockString
        }
        if let meeting, meeting.durationSeconds > 0 {
            return meeting.formattedDuration
        }
        return "00:00"
    }

    private var leftMeta: String {
        if isLive, let meeting {
            return meeting.sourceName.uppercased()
        }
        return controller.captureScopeDescription.uppercased()
    }

    private var rightMeta: String {
        let lang = Locale(identifier: controller.selectedLanguage.id).language.languageCode?.identifier.uppercased() ?? "EN"
        if let meeting, !meeting.speakers.isEmpty {
            let count = meeting.speakers.count
            return "\(count) \(count == 1 ? "SPEAKER" : "SPEAKERS") · \(lang)"
        }
        return controller.autoRecordZoom ? "AUTO ZOOM · \(lang)" : "READY · \(lang)"
    }

    var body: some View {
        RecessedOLEDWell(cornerRadius: 4.5) {
            VStack(spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    HStack(spacing: 7) {
                        HardwareLED(
                            color: paused ? AppTheme.ledAmber : (isLive ? AppTheme.signalOrange : AppTheme.ledMint),
                            isOn: isLive || !controller.phase.isBusy,
                            size: 6.5,
                            pulsing: isLive && !paused
                        )
                        Text(clockText)
                            .font(AppTheme.monoLabel(20, weight: .bold))
                            .foregroundStyle(AppTheme.oledInk)
                            .contentTransition(.numericText())
                    }

                    Spacer(minLength: 6)

                    LiveSpectrumBars(
                        meters: meters,
                        isActive: isLive && !paused,
                        barCount: 9,
                        maxHeight: 17,
                        barWidth: 2.6,
                        spacing: 2
                    )
                }

                HStack(spacing: 6) {
                    Text(leftMeta)
                        .font(AppTheme.monoLabel(8.5, weight: .semibold))
                        .foregroundStyle(AppTheme.oledDim)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(rightMeta)
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(isLive ? Color(hex: "#FF8A3D") : AppTheme.oledDim)
                        .lineLimit(1)
                }

                if isLive, let progress = meters.demoProgress {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1).fill(Color(hex: "#1E2129"))
                            RoundedRectangle(cornerRadius: 1)
                                .fill(AppTheme.signalOrange)
                                .frame(width: max(4, geo.size.width * CGFloat(min(1, max(0, progress)))))
                        }
                    }
                    .frame(height: 2.5)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }
}

// MARK: - Expanded Control Deck Compact Live OLED (20 Hz Isolated)

private struct ExpandedLiveOLED: View {
    @ObservedObject var meters: LiveMeters
    let paused: Bool

    var body: some View {
        RecessedOLEDWell(cornerRadius: 4) {
            HStack(spacing: 8) {
                HardwareLED(
                    color: paused ? AppTheme.ledAmber : AppTheme.signalOrange,
                    isOn: true,
                    size: 5.5,
                    pulsing: !paused
                )
                Text(meters.elapsedSeconds.deckClockString)
                    .font(AppTheme.monoLabel(12, weight: .bold))
                    .foregroundStyle(AppTheme.oledInk)
                    .contentTransition(.numericText())

                LiveSpectrumBars(
                    meters: meters,
                    isActive: !paused,
                    barCount: 6,
                    maxHeight: 12,
                    barWidth: 2.2,
                    spacing: 1.5
                )
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
        }
        .fixedSize()
    }
}

// MARK: - Compact Call Mode Quick Ask Module

private struct CompactQuickAskModule: View {
    @ObservedObject var controller: MeetingController
    @ObservedObject var qaJob: QAJob
    @ObservedObject var liveCaptions: LiveCaptions
    let meeting: MeetingRecord
    let isLive: Bool
    @Binding var questionDraft: String
    @Binding var showAnswerCard: Bool
    let onExpandToAsk: () -> Void
    var onToast: (String, String) -> Void

    private var isAskingHere: Bool { qaJob.isRunning && qaJob.meetingID == meeting.id }
    private var hasTranscriptContent: Bool {
        !meeting.segments.isEmpty || (isLive && !liveCaptions.items.isEmpty)
    }
    private var canAsk: Bool {
        !qaJob.isRunning && hasTranscriptContent && MeetingSummarizer.unavailableReason == nil
    }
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
                        Button("Open") { onExpandToAsk() }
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
                            if qaJob.answerText.isEmpty {
                                Text("Reading transcript…")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.inkTertiary)
                            } else {
                                MarkdownText(text: qaJob.answerText)
                            }
                        } else if let error = qaJob.error, qaJob.meetingID == meeting.id {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(AppTheme.ledAmber)
                        } else if let entry = latestEntry {
                            MarkdownText(text: entry.answer)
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
                TextField(isLive ? "Ask live call…" : "Ask about this call…", text: $questionDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(AppTheme.ink)
                    .disabled(!canAsk)
                    .onSubmit { submit(questionDraft) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .recessedWell(cornerRadius: 4)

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
                    .disabled(!canAsk)
                } else {
                    Button {
                        submit(isLive
                               ? "Catch me up on what has been discussed so far, especially the last few minutes."
                               : "What are the top 3 takeaways and action items from this meeting?")
                    } label: {
                        Text(isLive ? "Catch up" : "Recap")
                            .font(AppTheme.monoLabel(9, weight: .bold))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                    }
                    .buttonStyle(HardwareKeyButtonStyle())
                    .disabled(!canAsk)
                    .opacity(canAsk ? 1 : 0.45)
                }
            }
            .padding(7)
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
    let isLive: Bool
    let hasContent: Bool
    let onSubmitQuestion: (String) -> Void
    @State private var draft = ""

    private var unavailable: Bool { MeetingSummarizer.unavailableReason != nil }
    private var canSubmit: Bool { hasContent && !unavailable }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkle")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(AppTheme.signalOrange)

            TextField(isLive ? "Ask live call…" : "Ask a question about this transcript…", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(AppTheme.ink)
                .disabled(!canSubmit)
                .onSubmit { send(draft) }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .recessedWell(cornerRadius: 4)

            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    send(isLive
                         ? "Catch me up on what has been discussed so far, especially the last few minutes."
                         : "List every action item, who owns it, and any deadline mentioned.")
                } label: {
                    Text(isLive ? "CATCH UP" : "ACTIONS")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle())
                .disabled(!canSubmit)
                .opacity(canSubmit ? 1 : 0.45)
            } else {
                Button {
                    send(draft)
                } label: {
                    Text("ASK")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange))
                .disabled(!canSubmit)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(hex: "#1C1F26"))
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
        }
    }

    private func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canSubmit else { return }
        draft = ""
        onSubmitQuestion(trimmed)
    }
}

// MARK: - Sidebar Search Field & Tag Bar

struct SidebarSearchField: View {
    @Binding var text: String
    var prompt = "Search…"

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AppTheme.inkTertiary)

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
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

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                tagPill(title: "All", isSelected: selectedTag == nil) {
                    withAnimation(.easeOut(duration: 0.12)) { selectedTag = nil }
                }
                ForEach(tags, id: \.self) { tag in
                    let isSelected = selectedTag?.caseInsensitiveCompare(tag) == .orderedSame
                    tagPill(title: "#\(tag)", isSelected: isSelected) {
                        withAnimation(.easeOut(duration: 0.12)) { selectedTag = isSelected ? nil : tag }
                    }
                }
            }
            .padding(.horizontal, 8)
        }
    }

    private func tagPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .foregroundStyle(isSelected ? AppTheme.signalOrange : AppTheme.inkSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    isSelected ? AppTheme.signalOrange.opacity(0.16) : AppTheme.wellFill,
                    in: RoundedRectangle(cornerRadius: 3, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .strokeBorder(isSelected ? AppTheme.signalOrange.opacity(0.65) : AppTheme.hairline, lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Clean Archive Row

private struct MeetingRow: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let isPaused: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    var onDelete: (() -> Void)? = nil

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 3.5) {
                HStack(spacing: 5) {
                    if isPaused {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                    } else if isLive {
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                    }

                    Text(meeting.title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AppTheme.ink : AppTheme.inkSecondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if isHovered, let onDelete {
                        Button {
                            onDelete()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(AppTheme.inkTertiary)
                                .frame(width: 16, height: 15)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Delete recording")
                    } else if meeting.durationSeconds > 0 && !isLive {
                        Text(meeting.formattedDuration)
                            .font(AppTheme.monoLabel(8.5, weight: .medium))
                            .foregroundStyle(AppTheme.inkTertiary)
                    }
                }

                HStack(spacing: 5) {
                    Text(metaText)
                        .font(AppTheme.monoLabel(8.5, weight: .medium))
                        .foregroundStyle(isLive ? (isPaused ? AppTheme.ledAmber : AppTheme.signalOrange) : AppTheme.inkTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    SpeakerDotCluster(speakers: meeting.speakers)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isSelected ? AppTheme.selectedRow : (isHovered ? AppTheme.hoverRow : Color.clear))
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(AppTheme.signalOrange)
                        .frame(width: 2.5)
                        .padding(.vertical, 4)
                }
            }
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(meeting.title)
    }

    private var metaText: String {
        if isPaused { return "Paused · \(meeting.formattedDuration)" }
        if isLive { return "Recording · \(meeting.sourceName)" }
        if Calendar.current.isDateInToday(meeting.createdAt) {
            return "Today · \(meeting.createdAt.formatted(date: .omitted, time: .shortened))"
        }
        return meeting.createdAt.formatted(.dateTime.month(.abbreviated).day())
    }
}

// MARK: - Empty Ready Views (Expanded & Compact)

private struct StudioEmptyView: View {
    let scope: String
    let isBusy: Bool
    let onRecord: () -> Void
    let onImport: () -> Void
    let onDemo: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            RecessedOLEDWell(cornerRadius: 6) {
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

                    Text("Input: \(scope) — live speakers, local Q&A, and private summaries.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(AppTheme.oledDim)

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
            Text(scope)
                .font(AppTheme.monoLabel(9.5, weight: .medium))
                .foregroundStyle(AppTheme.inkTertiary)
                .multilineTextAlignment(.center)
            HStack(spacing: 6) {
                Button(action: onImport) {
                    Text("Import…")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                }
                .buttonStyle(HardwareKeyButtonStyle())

                Button(action: onDemo) {
                    Text("Demo")
                        .font(AppTheme.monoLabel(9, weight: .bold))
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

private struct CallAudioNotice: View {
    @ObservedObject var meters: LiveMeters
    let source: AudioCaptureSource
    var horizontalPadding: CGFloat = 14
    @State private var dismissed = false

    private var message: String {
        let permission = "Meeting Pony is allowed in System Settings → Privacy & Security → Screen & System Audio Recording. A rebuilt copy may need to be removed from that list and allowed again."
        if source.isZoom {
            return "No Zoom audio yet. Check that Zoom has joined computer audio and that \(permission)"
        }
        let name = source.isAllSystemAudio ? "system audio" : "audio from \(source.name)"
        return "No \(name) yet. If others are speaking, check that \(permission)"
    }

    var body: some View {
        if !dismissed && meters.waitingForRemoteAudio {
            ErrorStrip(message: message) {
                dismissed = true
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 8)
        }
    }
}

private struct ErrorStrip: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(AppTheme.ink)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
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
        .background(AppTheme.ledAmber.opacity(0.13), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.ledAmber.opacity(0.42), lineWidth: 1)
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
