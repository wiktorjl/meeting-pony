import AppKit
import SwiftUI

struct TranscriptView: View {
    @ObservedObject var controller: MeetingController
    let meeting: MeetingRecord
    let isLive: Bool
    var isCompact: Bool = false
    @Binding var targetSegmentID: UUID?
    let onBrowseSpeaker: (UUID) -> Void
    var searchQuery: String = ""
    var activeTagFilter: String? = nil
    var onSelectTag: (String) -> Void = { _ in }
    var onToast: (String, String) -> Void = { _, _ in }
    var statusBanner: AnyView? = nil

    @State private var editingSpeaker: SpeakerProfile?
    @State private var editingSegmentID: UUID?
    @State private var filteredSpeakerID: UUID?
    @State private var followLive = true
    /// Keeps the played line in view until the user scrolls away.
    @State private var followReplay = true
    @State private var scrollState = TranscriptScrollState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var paused: Bool { isLive && controller.phase.isPaused }

    private var displayedSegments: [TranscriptSegment] {
        guard let filteredSpeakerID else { return meeting.segments }
        return meeting.segments.filter { $0.speakerId == filteredSpeakerID }
    }

    private var unidentifiedSpeakers: Set<UUID> {
        Set(meeting.speakers.filter { $0.isUnidentified == true }.map(\.id))
    }

    private var canReplay: Bool { !isLive && controller.canReplay(meeting.id) }

    private var showEnglishOnlyControl: Bool {
        meeting.hasTranslations
            || meeting.translationTargetLanguage != nil
            || (isLive && controller.isLiveTranslationEnabled)
    }

    private var canOfferTranslateButton: Bool {
        !isLive && meeting.segments.contains(where: meeting.needsEnglishTranslation)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isCompact {
                expandedTranscriptSubBar
            }

            if let statusBanner {
                statusBanner
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if isCompact {
                            CompactSpeakerStrip(
                                meeting: meeting,
                                controller: controller,
                                filteredSpeakerID: $filteredSpeakerID
                            )
                        } else {
                            CompactMeetingHeader(
                                meeting: meeting,
                                isLive: isLive,
                                meters: controller.meters,
                                filteredSpeakerID: $filteredSpeakerID,
                                onRenameMeeting: { newTitle in
                                    controller.updateMeetingTitle(meetingID: meeting.id, newTitle: newTitle)
                                },
                                controller: controller
                            )
                            .padding(.bottom, 8)
                        }

                    if let filteredID = filteredSpeakerID,
                       let filteredSpeaker = meeting.speaker(for: filteredID) {
                        SpeakerFilterNotice(speaker: filteredSpeaker) {
                            if reduceMotion {
                                filteredSpeakerID = nil
                            } else {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    filteredSpeakerID = nil
                                }
                            }
                        }
                        .padding(.bottom, 8)
                    }

                    if meeting.segments.isEmpty && !isLive {
                        EmptyTranscriptCard()
                            .padding(.top, 4)
                    } else {
                        let liveTail = (isLive && !paused && filteredSpeakerID == nil) ? meeting.segments.last : nil
                        let rows = TranscriptParagraph.group(displayedSegments, unidentified: unidentifiedSpeakers, target: targetSegmentID)
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, paragraph in
                            let previous = index > 0 ? rows[index - 1].last : nil
                            let segment = paragraph.first
                            TranscriptRow(
                                controller: controller,
                                meetingID: meeting.id,
                                paragraph: paragraph,
                                speaker: meeting.speaker(for: segment.speakerId),
                                allSpeakers: meeting.speakers,
                                suggestion: suggestedName(for: segment.speakerId),
                                isTarget: targetSegmentID == segment.id,
                                continuation: segment.continues(previous) && meeting.speaker(for: segment.speakerId)?.isUnidentified != true,
                                isCompact: isCompact,
                                onBrowseSpeaker: onBrowseSpeaker,
                                liveTail: paragraph.last.id == liveTail?.id ? controller.liveCaptions : nil,
                                searchQuery: searchQuery,
                                editingSegmentID: $editingSegmentID,
                                onRename: { editingSpeaker = $0 },
                                onReassign: { lineID, newID in
                                    controller.reassignSegment(
                                        meetingID: meeting.id,
                                        segmentID: lineID,
                                        newSpeakerID: newID
                                    )
                                },
                                onCopy: {
                                    let name = meeting.speaker(for: segment.speakerId)?.label ?? "Speaker"
                                    let copiedBody: String
                                    if controller.englishOnlyTranscript {
                                        copiedBody = paragraph.lines.map { $0.displayText(englishOnly: true) }.joined(separator: " ")
                                    } else if let translated = segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                                              !translated.isEmpty, translated != segment.text {
                                        copiedBody = "\(segment.text)\n\(translated)"
                                    } else {
                                        copiedBody = paragraph.lines.map(\.text).joined(separator: " ")
                                    }
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("[\(segment.formattedTime)] \(name): \(copiedBody)", forType: .string)
                                    onToast("doc.on.doc", "Copied line")
                                },
                                englishOnly: controller.englishOnlyTranscript,
                                onPlay: canReplay ? { controller.playAudio(meeting.id, from: $0) } : nil
                            )
                            .background { if canReplay { ReplayHighlight(cursor: controller.replay.cursor, lines: paragraph.lines) } }
                            .id(segment.id)
                        }

                        if isLive && !paused && filteredSpeakerID == nil {
                            LiveCaptionsSection(
                                captions: controller.liveCaptions,
                                meters: controller.meters,
                                sourceName: meeting.sourceName,
                                showPlaceholder: meeting.segments.isEmpty,
                                isCompact: isCompact,
                                continuesLineOf: meeting.segments.last.map { ($0.speakerId, $0.source) },
                                englishOnly: controller.englishOnlyTranscript,
                                onChange: {
                                    scrollToBottomIfFollowing(proxy)
                                }
                            )
                        }
                    }

                    Color.clear
                        .frame(height: 18)
                        .padding(.bottom, 12)
                        .id(Self.bottomID)
                }
                .frame(maxWidth: isCompact ? .infinity : 760, alignment: .leading)
                .padding(.horizontal, isCompact ? 10 : 18)
                .padding(.top, isCompact ? 8 : 14)
                .frame(maxWidth: .infinity)
            }
            .background(AppTheme.surfacePrimary)
            .background {
                if canReplay {
                    ReplayFollower(player: controller.replay, cursor: controller.replay.cursor, onStart: { followReplay = true }) { id in
                        guard followReplay, !scrollState.userIsScrolling, editingSegmentID == nil, targetSegmentID == nil,
                              let row = TranscriptParagraph.group(displayedSegments, unidentified: unidentifiedSpeakers)
                                .first(where: { $0.lines.contains { $0.id == id } }) else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                            proxy.scrollTo(row.id, anchor: UnitPoint(x: 0.5, y: 0.3))
                        }
                    }
                }
            }
            .task(id: targetSegmentID) {
                guard let target = targetSegmentID else { return }
                defer { if targetSegmentID == target { targetSegmentID = nil } }
                guard meeting.segments.contains(where: { $0.id == target }) else { return }
                filteredSpeakerID = nil
                if isLive { followLive = false }
                await Task.yield()
                guard !Task.isCancelled else { return }
                scrollState.lastProgrammaticScrollAt = Date()
                proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.25))
                try? await Task.sleep(for: .seconds(3))
            }
            .onScrollPhaseChange { _, phase in
                scrollState.userIsScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
                if scrollState.userIsScrolling && followReplay { followReplay = false }
            }
            .onScrollGeometryChange(for: TranscriptScrollMetrics.self) { geo in
                TranscriptScrollMetrics(
                    offsetY: geo.visibleRect.minY,
                    visibleHeight: geo.visibleRect.height,
                    visibleMaxY: geo.visibleRect.maxY,
                    contentHeight: geo.contentSize.height
                )
            } action: { old, new in
                guard isLive else { return }
                let recentlyProgrammatic = Date().timeIntervalSince(scrollState.lastProgrammaticScrollAt) < 0.35
                let scrolledUp = new.offsetY < old.offsetY - 1.0
                let scrolledDown = new.offsetY > old.offsetY + 1.0
                let contentChanged = abs(new.contentHeight - old.contentHeight) >= 1.0
                let contentGrew = new.contentHeight > old.contentHeight + 0.5
                let viewportShrank = new.visibleHeight < old.visibleHeight - 1.0

                if scrollState.userIsScrolling && scrolledUp && !new.isAtBottom {
                    if followLive { followLive = false }
                } else if !recentlyProgrammatic && !contentChanged && !viewportShrank && new.offsetY < old.offsetY - 6.0 && !new.isAtBottom {
                    if followLive { followLive = false }
                } else if !followLive && new.isAtBottom && (scrollState.userIsScrolling || scrolledDown) {
                    followLive = true
                } else if followLive && !paused && !scrollState.userIsScrolling && editingSegmentID == nil && !new.isAtBottom && (contentGrew || viewportShrank) {
                    scheduleScrollToBottom(proxy)
                }
            }
            .onAppear {
                if isLive && !paused && targetSegmentID == nil {
                    followLive = true
                    scheduleScrollToBottom(proxy)
                }
            }
            .onChange(of: meeting.id) { _, _ in
                filteredSpeakerID = nil
                followLive = true
                if isLive && !paused {
                    scheduleScrollToBottom(proxy)
                }
            }
            .onChange(of: isLive) { _, live in
                if live {
                    followLive = true
                    scheduleScrollToBottom(proxy)
                }
            }
            .onChange(of: paused) { _, isPaused in
                if isLive && !isPaused && followLive {
                    scheduleScrollToBottom(proxy)
                }
            }
            .onChange(of: meeting.segments.count) { _, _ in
                scheduleScrollToBottom(proxy)
            }
            .onChange(of: meeting.segments.last?.text) { _, _ in
                scheduleScrollToBottom(proxy)
            }
            .onChange(of: meeting.segments.last?.translatedText) { _, _ in
                scheduleScrollToBottom(proxy)
            }
            .overlay(alignment: .bottom) {
                if isLive && !paused && !followLive && editingSegmentID == nil {
                    Button {
                        followLive = true
                        scrollToBottom(proxy, animated: true)
                    } label: {
                        RecessedOLEDWell(cornerRadius: 3.5) {
                            HStack(spacing: 6) {
                                HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                                Text("JUMP TO LIVE")
                                    .font(AppTheme.monoLabel(9, weight: .bold))
                                    .tracking(0.6)
                                    .foregroundStyle(AppTheme.oledInk)
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(AppTheme.signalOrange)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                        }
                        .shadow(color: .black.opacity(0.6), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 12)
                    .transition(reduceMotion ? .identity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.85), value: followLive)
        }
        }
        .sheet(item: $editingSpeaker) { initial in
            if let speaker = meeting.speaker(for: initial.id) {
                DeckModule(cornerRadius: 0) {
                    VStack(spacing: 0) {
                        DeckModuleHeader(title: "SPEAKER PROFILE", height: 26)
                        SpeakerEditor(controller: controller, meetingID: meeting.id, speaker: speaker)
                            .padding(16)
                    }
                }
                .frame(width: 392)
                .preferredColorScheme(.dark)
            }
        }
    }

    private var expandedTranscriptSubBar: some View {
        DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
            HardwareLED(
                color: isLive ? (paused ? AppTheme.ledAmber : AppTheme.ledMint) : AppTheme.signalOrange,
                isOn: true,
                size: 5,
                pulsing: isLive && !paused
            )

            Text(isLive ? (paused ? "PAUSED" : "LIVE TRANSCRIPT") : "TRANSCRIPT")
                .font(AppTheme.monoLabel(9, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(AppTheme.inkSecondary)

            if !meeting.segments.isEmpty {
                let n = meeting.segments.count
                WinampTelemetryBadge(
                    text: "\(n) \(n == 1 ? "LINE" : "LINES")",
                    tint: AppTheme.oledDim,
                    isLit: false
                )
            }

            if showEnglishOnlyControl {
                EnglishOnlyTogglePill(isOn: Binding(
                    get: { controller.englishOnlyTranscript },
                    set: { controller.englishOnlyTranscript = $0 }
                ))
            }

            if canOfferTranslateButton {
                let translating = controller.translatingMeetingIDs.contains(meeting.id)
                Button {
                    Task { await controller.translateUntranslatedSegments(in: meeting.id) }
                } label: {
                    HStack(spacing: 4) {
                        if translating {
                            ProgressView().controlSize(.mini)
                        }
                        Text(translating ? "TRANSLATING…" : "TRANSLATE → EN")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .tracking(0.4)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .frame(height: 21)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                .disabled(translating)
            }

            Spacer(minLength: 6)

            MeetingTagsBar(
                tags: meeting.tags,
                allTags: controller.allTags,
                activeTagFilter: activeTagFilter,
                onAddTags: { input in controller.addTags(from: input, to: meeting.id) },
                onRemoveTag: { tag in controller.removeTag(tag, from: meeting.id) },
                onSelectTag: onSelectTag
            )
        }
    }

    private func suggestedName(for id: UUID) -> String? {
        guard let match = controller.recognition.match(for: id), match.kind == .suggested else { return nil }
        return controller.recognition.profile(match.profileID)?.name
    }

    private func scrollToBottomIfFollowing(_ proxy: ScrollViewProxy) {
        scheduleScrollToBottom(proxy)
    }

    private func scheduleScrollToBottom(_ proxy: ScrollViewProxy) {
        guard isLive && !paused && followLive && !scrollState.userIsScrolling && editingSegmentID == nil && targetSegmentID == nil else { return }
        guard !scrollState.scrollScheduled else { return }
        scrollState.scrollScheduled = true
        DispatchQueue.main.async {
            scrollState.scrollScheduled = false
            guard isLive && !paused && followLive && !scrollState.userIsScrolling && editingSegmentID == nil && targetSegmentID == nil else { return }
            scrollToBottom(proxy)
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = false) {
        scrollState.lastProgrammaticScrollAt = Date()
        if animated && !reduceMotion {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        }
    }

    private static let bottomID = "transcript-bottom"
}

/// Non-observable reference box for scroll bookkeeping so timestamp and phase updates
/// never trigger SwiftUI `TranscriptView.body` invalidation.
private final class TranscriptScrollState {
    var lastProgrammaticScrollAt: Date = .distantPast
    var userIsScrolling = false
    var scrollScheduled = false
}

private struct TranscriptScrollMetrics: Equatable {
    let offsetY: CGFloat
    let visibleHeight: CGFloat
    let visibleMaxY: CGFloat
    let contentHeight: CGFloat

    var distanceFromBottom: CGFloat {
        max(0, contentHeight - visibleMaxY)
    }

    var isAtBottom: Bool {
        distanceFromBottom <= 24
    }
}

// MARK: - Streamlined Meeting Header (Expanded Mode)

private struct CompactMeetingHeader: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let meters: LiveMeters
    @Binding var filteredSpeakerID: UUID?
    let onRenameMeeting: (String) -> Void
    let controller: MeetingController

    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var totalTalkTime: TimeInterval {
        meeting.speakers.reduce(0) { $0 + $1.totalSpeakingSeconds }
    }

    private var subtitle: String {
        var parts = [meeting.sourceName]
        if isLive && controller.phase.canStop { parts.append(controller.transcriptionEngineLabel) }
        parts.append(meeting.createdAt.formatted(date: .abbreviated, time: .shortened))
        if !isLive && meeting.durationSeconds > 0 {
            parts.append(meeting.formattedDuration)
        }
        if let langID = meeting.languageIdentifier, !SupportedSpeechLanguage.isEnglishLocale(langID) {
            let short = SupportedSpeechLanguage.shortDisplayName(for: langID)
            let translated = meeting.translationTargetLanguage != nil || meeting.hasTranslations || (isLive && controller.isLiveTranslationEnabled)
            parts.append(translated ? "\(short) → EN" : short)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Title + Inline Metadata
            VStack(alignment: .leading, spacing: 3) {
                if isEditingTitle {
                    TextField("Meeting title", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .recessedWell(cornerRadius: 3, accentBorder: AppTheme.signalOrange)
                        .focused($titleFieldFocused)
                        .onSubmit(commitTitle)
                        .onExitCommand { isEditingTitle = false }
                        .onChange(of: titleFieldFocused) { _, focused in
                            if !focused && isEditingTitle { commitTitle() }
                        }
                } else {
                    Button {
                        titleDraft = meeting.title
                        isEditingTitle = true
                        DispatchQueue.main.async { titleFieldFocused = true }
                    } label: {
                        Text(meeting.title)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(AppTheme.ink)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                    }
                    .buttonStyle(.plain)
                    .help("Click to rename recording")
                }

                Text(subtitle.uppercased())
                    .font(AppTheme.monoLabel(9, weight: .medium))
                    .tracking(0.5)
                    .foregroundStyle(AppTheme.inkTertiary)
                    .lineLimit(1)
            }

            if isLive && controller.phase.canStop {
                LiveProgressStrip(meters: meters)
            } else if let echoes = meeting.microphoneEchoes {
                Button {
                    controller.toggleMicrophoneEchoes(meetingID: meeting.id)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: echoes.restored ? "waveform.slash" : "waveform")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(echoes.restored
                             ? "HIDE REPEATED MICROPHONE AUDIO"
                             : "\(echoes.lines.count) LIKELY MIC ECHOES HIDDEN · SHOW ORIGINAL")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                    }
                    .foregroundStyle(AppTheme.ledBlue)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .recessedWell(cornerRadius: 3)
                }
                .buttonStyle(.plain)
            }

            // Inline Speaker Legend Chips (click to edit / remember / solo)
            if !meeting.speakers.isEmpty {
                SpeakerWrapLayout(spacing: 5) {
                    ForEach(meeting.speakers) { speaker in
                        SpeakerChipButton(
                            speaker: speaker,
                            totalTalkTime: totalTalkTime,
                            isFiltered: filteredSpeakerID == speaker.id,
                            controller: controller,
                            meetingID: meeting.id,
                            onToggleFilter: {
                                if reduceMotion {
                                    filteredSpeakerID = (filteredSpeakerID == speaker.id) ? nil : speaker.id
                                } else {
                                    withAnimation(.easeOut(duration: 0.14)) {
                                        filteredSpeakerID = (filteredSpeakerID == speaker.id) ? nil : speaker.id
                                    }
                                }
                            }
                        )
                    }
                }
            }

            EtchedSeam(axis: .horizontal)
                .padding(.top, 2)
        }
        .onChange(of: meeting.id) { _, _ in isEditingTitle = false }
    }

    private func commitTitle() {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != meeting.title {
            onRenameMeeting(trimmed)
        }
        isEditingTitle = false
    }
}

// MARK: - Compact Mode Inline Speaker Strip

private struct CompactSpeakerStrip: View {
    let meeting: MeetingRecord
    @ObservedObject var controller: MeetingController
    @Binding var filteredSpeakerID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var totalTalkTime: TimeInterval {
        meeting.speakers.reduce(0) { $0 + $1.totalSpeakingSeconds }
    }

    var body: some View {
        if !meeting.speakers.isEmpty {
            SpeakerWrapLayout(spacing: 5) {
                ForEach(meeting.speakers) { speaker in
                    SpeakerChipButton(
                        speaker: speaker,
                        totalTalkTime: totalTalkTime,
                        isFiltered: filteredSpeakerID == speaker.id,
                        controller: controller,
                        meetingID: meeting.id,
                        compact: true,
                        onToggleFilter: {
                            if reduceMotion {
                                filteredSpeakerID = (filteredSpeakerID == speaker.id) ? nil : speaker.id
                            } else {
                                withAnimation(.easeOut(duration: 0.14)) {
                                    filteredSpeakerID = (filteredSpeakerID == speaker.id) ? nil : speaker.id
                                }
                            }
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8)
        }
    }
}

/// Observes only `LiveMeters` to show file/demo import progress without re-rendering the transcript.
private struct LiveProgressStrip: View {
    @ObservedObject var meters: LiveMeters

    var body: some View {
        if let progress = meters.demoProgress {
            WinampProgressSlider(progress: progress, height: 9)
        }
    }
}

// MARK: - Compact Tags Controls

private struct MeetingTagsBar: View {
    let tags: [String]
    let allTags: [String]
    let activeTagFilter: String?
    let onAddTags: (String) -> Void
    let onRemoveTag: (String) -> Void
    let onSelectTag: (String) -> Void

    @State private var showAddPopover = false
    @State private var tagDraft = ""

    private var suggestedTags: [String] {
        allTags.filter { existing in
            !tags.contains { $0.caseInsensitiveCompare(existing) == .orderedSame }
        }
    }

    private var overflowTagCount: Int { max(0, tags.count - 3) }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(tags.prefix(3), id: \.self) { tag in
                tagChip(tag)
            }

            Button {
                tagDraft = ""
                showAddPopover = true
            } label: {
                HStack(spacing: 3) {
                    if overflowTagCount > 0 {
                        Text("+\(overflowTagCount)")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .tracking(0.4)
                    } else {
                        Image(systemName: tags.isEmpty ? "tag" : "plus")
                            .font(.system(size: 8.5, weight: .bold))
                        if tags.isEmpty {
                            Text("TAG")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                        }
                    }
                }
                .foregroundStyle(overflowTagCount > 0 ? AppTheme.activeHighlight : AppTheme.inkSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
            }
            .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
            .help(overflowTagCount > 0 ? "View all \(tags.count) tags or add more" : "Add tags to this recording")
            .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5)
                        Text(tags.isEmpty ? "ADD TAGS" : "TAGS")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.9)
                            .foregroundStyle(AppTheme.ink)
                    }

                    if !tags.isEmpty {
                        SpeakerWrapLayout(spacing: 5) {
                            ForEach(tags, id: \.self) { tag in
                                tagChip(tag)
                            }
                        }
                        .frame(maxWidth: 245, alignment: .leading)
                    }

                    HStack(spacing: 6) {
                        TextField("e.g. standup, design, q4", text: $tagDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(AppTheme.ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .recessedWell(cornerRadius: 3)
                            .frame(width: 185)
                            .onSubmit(commitTag)

                        Button {
                            commitTag()
                        } label: {
                            Text("ADD")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .tracking(0.5)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .frame(height: 25)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                        .disabled(tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !suggestedTags.isEmpty {
                        SpeakerWrapLayout(spacing: 5) {
                            ForEach(suggestedTags.prefix(10), id: \.self) { tag in
                                Button {
                                    onAddTags(tag)
                                } label: {
                                    Text("+ #\(tag.uppercased())")
                                        .font(AppTheme.monoLabel(8, weight: .bold))
                                        .foregroundStyle(AppTheme.inkSecondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .recessedWell(cornerRadius: 2.5)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: 245, alignment: .leading)
                    }
                }
                .padding(13)
                .background(AppTheme.moduleBottom)
                .preferredColorScheme(.dark)
            }
        }
    }

    private func tagChip(_ tag: String) -> some View {
        let active = activeTagFilter?.caseInsensitiveCompare(tag) == .orderedSame
        return HStack(spacing: 3) {
            Button {
                onSelectTag(tag)
            } label: {
                Text("#\(tag.uppercased())")
                    .font(AppTheme.monoLabel(8, weight: .bold))
                    .tracking(0.4)
                    .foregroundStyle(active ? AppTheme.activeHighlight : AppTheme.inkSecondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button {
                onRemoveTag(tag)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .buttonStyle(.plain)
            .help("Remove #\(tag)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(active ? AppTheme.selectedTint : AppTheme.wellFill, in: RoundedRectangle(cornerRadius: 3))
        .overlay(
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(active ? AppTheme.signalOrange.opacity(0.6) : AppTheme.hairline, lineWidth: 0.75)
        )
    }

    private func commitTag() {
        let trimmed = tagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAddTags(trimmed)
        tagDraft = ""
        showAddPopover = false
    }
}

// MARK: - Inline Speaker Chip + Popover

private struct SpeakerChipButton: View {
    let speaker: SpeakerProfile
    let totalTalkTime: TimeInterval
    let isFiltered: Bool
    @ObservedObject var controller: MeetingController
    let meetingID: UUID
    var compact: Bool = false
    let onToggleFilter: () -> Void

    @State private var showPopover = false

    private var shareRatio: Double {
        guard totalTalkTime > 0 else { return 0 }
        return min(1.0, max(0.0, speaker.totalSpeakingSeconds / totalTalkTime))
    }

    var body: some View {
        Button {
            showPopover = true
        } label: {
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(speaker.color)
                    .frame(width: 6, height: 6)

                Text(speaker.label)
                    .font(.system(size: compact ? 10 : 10.5, weight: .semibold))
                    .foregroundStyle(isFiltered ? AppTheme.ink : AppTheme.inkSecondary)
                    .lineLimit(1)

                if let match = controller.recognition.match(for: speaker.id),
                   let profile = controller.recognition.profile(match.profileID),
                   match.kind == .suggested {
                    Text("? \(profile.name)")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                        .lineLimit(1)
                }

                if totalTalkTime > 1 && speaker.totalSpeakingSeconds > 0 {
                    Text("\(Int((shareRatio * 100).rounded()))%")
                        .font(AppTheme.monoLabel(8.5, weight: .medium))
                        .foregroundStyle(AppTheme.inkTertiary)
                }
            }
            .padding(.horizontal, compact ? 6 : 7)
            .padding(.vertical, compact ? 3 : 4)
            .background(
                isFiltered ? AppTheme.selectedTint : AppTheme.wellFill,
                in: RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .strokeBorder(isFiltered ? AppTheme.signalOrange.opacity(0.75) : AppTheme.hairline, lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
        .help("Rename, remember voice, or filter \(speaker.label)")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 11) {
                if speaker.isUnidentified == true {
                    Text("This voice could not be identified. Use a sentence’s speaker menu to assign it to a speaker.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                } else {
                    SpeakerEditor(controller: controller, meetingID: meetingID, speaker: speaker)
                }
                Divider()

                if speaker.totalSpeakingSeconds > 0 || speaker.segmentCount > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(speaker.segmentCount) \(speaker.segmentCount == 1 ? "line" : "lines") · \(speaker.totalSpeakingSeconds.conciseSpeakingDuration)")
                                .font(AppTheme.monoLabel(9.5, weight: .medium))
                                .foregroundStyle(AppTheme.inkSecondary)
                            Spacer()
                            if totalTalkTime > 0 {
                                Text("\(Int((shareRatio * 100).rounded()))%")
                                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                                    .foregroundStyle(speaker.color)
                            }
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1.5).fill(AppTheme.wellFill)
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(speaker.color)
                                    .frame(width: max(4, geo.size.width * CGFloat(shareRatio)))
                            }
                        }
                        .frame(height: 4.5)
                    }
                }

                Button {
                    showPopover = false
                    onToggleFilter()
                } label: {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: isFiltered, size: 5)
                        Text(isFiltered ? "SHOW ALL SPEAKERS" : "FILTER TO \(speaker.label.uppercased())")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .tracking(0.5)
                        Spacer()
                    }
                    .foregroundStyle(AppTheme.ink)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: isFiltered ? .active : .standard))
            }
            .padding(14)
            .frame(width: 320)
            .background(AppTheme.moduleBottom)
            .preferredColorScheme(.dark)
        }
    }
}

private struct SpeakerFilterNotice: View {
    let speaker: SpeakerProfile
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 1.5).fill(speaker.color).frame(width: 6, height: 6)
            Text("Showing only \(speaker.label)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AppTheme.ink)
            Spacer()
            Button("Show all", action: onClear)
                .buttonStyle(.plain)
                .font(AppTheme.monoLabel(9, weight: .bold))
                .foregroundStyle(AppTheme.signalOrange)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AppTheme.selectedTint, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.signalOrange.opacity(0.45), lineWidth: 1)
        )
    }
}

// MARK: - Clean Transcript Row

private struct TranscriptRow: View {
    let controller: MeetingController
    let meetingID: UUID
    let paragraph: TranscriptParagraph
    private var segment: TranscriptSegment { paragraph.first }
    let speaker: SpeakerProfile?
    let allSpeakers: [SpeakerProfile]
    let suggestion: String?
    let isTarget: Bool
    let continuation: Bool
    var isCompact: Bool = false
    let onBrowseSpeaker: (UUID) -> Void
    var liveTail: LiveCaptions? = nil
    var searchQuery: String = ""
    @Binding var editingSegmentID: UUID?
    let onRename: (SpeakerProfile) -> Void
    let onReassign: (UUID, UUID) -> Void
    let onCopy: () -> Void
    var englishOnly: Bool = false
    /// Plays the recording from a time. Nil when this meeting has no saved audio.
    var onPlay: ((TimeInterval) -> Void)? = nil

    @State private var isHovered = false
    @State private var showReview = false
    @State private var assigningSpeaker = false
    @State private var assignedName = ""
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var speakerColor: Color { speaker?.color ?? AppTheme.signalOrange }

    var body: some View {
        VStack(alignment: .leading, spacing: 3.5) {
            if !continuation || isTarget {
                speakerHeader
            }

            EditableTranscriptText(
                controller: controller,
                meetingID: meetingID,
                segment: segment,
                paragraph: paragraph,
                query: searchQuery,
                editingSegmentID: $editingSegmentID,
                liveTail: liveTail,
                accentColor: speakerColor,
                englishOnly: englishOnly,
                fontSize: isCompact ? 12 : 13.5
            )
            .foregroundStyle(AppTheme.ink.opacity(0.9))
            .padding(.leading, 12)
            .overlay(alignment: .leading) {
                if continuation && !isTarget {
                    Menu {
                        lineOptions
                        Button("Copy paragraph", action: onCopy)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(speakerColor)
                            .opacity(isHovered ? 1 : 0)
                            .frame(width: 12, height: 18)
                            .contentShape(Rectangle())
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Sentence by \(speaker?.label ?? "Speaker")")
                    .help("Assign a sentence or copy this paragraph")
                }
            }

            if segment.needsReview {
                Button { showReview = true } label: {
                    Label("CHECK WORDS", systemImage: "exclamationmark.triangle")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                }
                .padding(.leading, 12)
                .buttonStyle(.plain)
                .popover(isPresented: $showReview) { reviewPopover }
            }

            if !englishOnly,
               let translated = segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !translated.isEmpty,
               translated != segment.text {
                HStack(alignment: .top, spacing: 5) {
                    Text("EN")
                        .font(AppTheme.monoLabel(8, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .padding(.top, 2.5)
                    HighlightedTranscriptText(source: translated, query: searchQuery)
                        .font(.system(size: isCompact ? 11.5 : 12.5))
                        .lineSpacing(3)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 12)
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, isCompact ? 6 : 8)
        .padding(.vertical, continuation && !isTarget ? 4 : (isCompact ? 6 : 9))
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isTarget ? AppTheme.selectedTint : (isHovered ? AppTheme.hoverRow : Color.clear))
        )
        .overlay(alignment: .leading) {
            if isTarget {
                RoundedRectangle(cornerRadius: 1)
                    .fill(AppTheme.signalOrange)
                    .frame(width: 2.5)
                    .padding(.vertical, 3)
            }
        }
        .alert("Who said this sentence?", isPresented: $assigningSpeaker) {
            TextField("Speaker name", text: $assignedName)
            Button("Assign") {
                controller.assignUnidentifiedLine(meetingID: meetingID, segmentID: segment.id, name: assignedName)
            }
            .disabled(assignedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only this sentence will change. No voiceprint will be saved.")
        }
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.08)) {
                    isHovered = hovering
                }
            }
        }
    }

    private var speakerHeader: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(speakerColor)
                .frame(width: 6, height: 6)
                .shadow(color: speakerColor.opacity(0.55), radius: 2)

            Menu {
                lineOptions
            } label: {
                HStack(spacing: 4) {
                    Text(speaker?.label ?? "Speaker")
                        .font(.system(size: isCompact ? 11 : 12, weight: .bold))
                        .foregroundStyle(isCompact ? speakerColor : AppTheme.ink)
                        .lineLimit(1)

                    if isHovered {
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(AppTheme.inkTertiary)
                    }
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("Rename, remember a voice, or reassign this line")

            Button { onPlay?(segment.startTime) } label: {
            HStack(spacing: 3) {
                if onPlay != nil {
                    Image(systemName: "play.fill")
                        .font(.system(size: 6, weight: .bold))
                        .foregroundStyle(AppTheme.ledBlue)
                }
                Text(segment.formattedTime)
            }
                .font(AppTheme.monoLabel(isCompact ? 8.5 : 9, weight: .bold))
                .foregroundStyle(isTarget ? AppTheme.signalOrange : AppTheme.oledDim)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(isTarget ? AppTheme.selectedTint : AppTheme.wellFill, in: RoundedRectangle(cornerRadius: 2.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5)
                        .strokeBorder(isTarget ? AppTheme.signalOrange.opacity(0.55) : AppTheme.hairlineSoft, lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .allowsHitTesting(onPlay != nil)
            .help(onPlay != nil ? "Play from here" : "")
            .accessibilityLabel(onPlay != nil ? "Play from \(segment.formattedTime)" : segment.formattedTime)

            if let suggestion, let speaker {
                Button {
                    onRename(speaker)
                } label: {
                    Text("Possibly \(suggestion)")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(AppTheme.ledAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 2.5))
                }
                .buttonStyle(.plain)
                .lineLimit(1)
            }

            Spacer()

            if isHovered && editingSegmentID != segment.id {
                Button(action: onCopy) {
                    Text("COPY")
                        .font(AppTheme.monoLabel(8, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .recessedWell(cornerRadius: 3)
                }
                .buttonStyle(.plain)
                .help("Copy this line")
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
    }

    @ViewBuilder private var lineOptions: some View {
        if let onPlay {
            Button("Play from Here", systemImage: "play.fill") { onPlay(segment.startTime) }
            Divider()
        }
        if speaker?.isUnidentified == true {
            Button("Name This Sentence’s Speaker…", systemImage: "person.badge.plus") {
                assignedName = ""
                assigningSpeaker = true
            }
        }
        if let speaker, speaker.isUnidentified != true {
            if let profileID = speaker.profileLink?.profileID {
                Button("View Across Meetings", systemImage: "person.text.rectangle") {
                    onBrowseSpeaker(profileID)
                }
            }
            Button {
                onRename(speaker)
            } label: {
                Label("Rename or Remember Voice…", systemImage: "person.crop.circle")
            }
        }
        if allSpeakers.count > 1 {
            Menu {
                if paragraph.following.isEmpty {
                    speakerChoices(for: segment)
                } else {
                    ForEach(paragraph.lines) { line in
                        Menu(String(line.text.prefix(65))) { speakerChoices(for: line) }
                    }
                }
            } label: {
                Label("Reassign Sentence", systemImage: "person.2")
            }
        }
    }

    @ViewBuilder private func speakerChoices(for line: TranscriptSegment) -> some View {
        ForEach(allSpeakers.filter { $0.id != speaker?.id }) { sp in
            Button(sp.label) { onReassign(line.id, sp.id) }
        }
    }

    private var reviewPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                Text("CHECK WORDING")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.ledAmber)
            }
            if let words = segment.uncertainWords, !words.isEmpty {
                Text("Low confidence in “\(words.joined(separator: " · "))”")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Text(segment.text)
                .font(.system(size: 12.5))
                .foregroundStyle(AppTheme.ink)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .recessedWell(cornerRadius: 3)

            if let alternative = segment.alternativeText {
                Text("SECOND PASS")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.inkTertiary)
                Text(alternative)
                    .font(.system(size: 12.5))
                    .foregroundStyle(AppTheme.ink)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .recessedWell(cornerRadius: 3)
            }

            Text("Click any sentence in the transcript to edit it directly.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkTertiary)

            HStack(spacing: 6) {
                Button {
                    showReview = false
                    controller.acceptTranscript(meetingID: meetingID, segmentID: segment.id)
                } label: {
                    Text("KEEP ORIGINAL")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))

                if let alternative = segment.alternativeText {
                    Button {
                        showReview = false
                        controller.correctTranscript(meetingID: meetingID, segmentID: segment.id,
                                                     replacing: segment.text, with: alternative, undoManager: undoManager)
                    } label: {
                        Text("USE SECOND PASS")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                }
            }
        }
        .frame(width: 295, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .background(AppTheme.moduleBottom)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Live Captions (20 Hz Isolated)

private struct LiveCaptionsSection: View {
    @ObservedObject var captions: LiveCaptions
    let meters: LiveMeters
    let sourceName: String
    let showPlaceholder: Bool
    var isCompact: Bool = false
    let continuesLineOf: (speakerId: UUID, source: AudioChannelSource)?
    var englishOnly: Bool = false
    let onChange: () -> Void

    var body: some View {
        Group {
            if captions.items.isEmpty && showPlaceholder {
                LiveListeningCard(meters: meters, sourceName: sourceName, isCompact: isCompact)
                    .padding(.top, 6)
            }
            ForEach(captions.items.filter { c in
                !(c.speakerId == continuesLineOf?.speakerId && c.source == continuesLineOf?.source)
            }) { caption in
                let color = Color(hex: caption.colorHex)
                VStack(alignment: .leading, spacing: 3.5) {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5, pulsing: true)
                        Text(caption.isProvisional ? "Identifying speaker…" : caption.speakerLabel)
                            .font(.system(size: isCompact ? 11 : 12, weight: .bold))
                            .foregroundStyle(isCompact ? color : AppTheme.ink)
                        Text("LIVE")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                    }

                    let cursor = Text(" ▌")
                        .font(.system(size: isCompact ? 11 : 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(AppTheme.signalOrange)
                    if let text = caption.displayText(englishOnly: englishOnly) {
                        let liveSegment = Text(text).foregroundStyle(AppTheme.ink.opacity(0.92))
                        Text("\(liveSegment)\(cursor)")
                            .font(.system(size: isCompact ? 12 : 13.5))
                            .lineSpacing(3.5)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 11)

                        if !englishOnly, let translated = caption.translatedText,
                           !translated.isEmpty, translated != caption.text {
                            HStack(alignment: .top, spacing: 5) {
                                Text("EN")
                                    .font(AppTheme.monoLabel(8, weight: .bold))
                                    .foregroundStyle(AppTheme.signalOrange)
                                    .padding(.top, 2)
                                Text(translated)
                                    .font(.system(size: isCompact ? 11.5 : 12.5))
                                    .foregroundStyle(AppTheme.inkSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.leading, 11)
                        }
                    } else {
                        let pending = Text("Translating…").italic().foregroundStyle(AppTheme.inkTertiary)
                        Text("\(pending)\(cursor)")
                            .font(.system(size: isCompact ? 12 : 13.5))
                            .padding(.leading, 11)
                    }
                }
                .padding(.horizontal, isCompact ? 6 : 8)
                .padding(.vertical, isCompact ? 6 : 9)
                .id("live-\(caption.id)")
            }
        }
        .onChange(of: captions.items) { _, _ in onChange() }
    }
}

private struct EnglishOnlyTogglePill: View {
    @Binding var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if reduceMotion {
                isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.12)) { isOn.toggle() }
            }
        } label: {
            HStack(spacing: 4) {
                HardwareLED(color: AppTheme.signalOrange, isOn: isOn, size: 4.5)
                Text("EN ONLY")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
            }
            .foregroundStyle(isOn ? AppTheme.signalOrange : AppTheme.inkSecondary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3.5)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isOn ? .active : .standard, cornerRadius: 3))
        .help(isOn ? "Showing English translations only" : "Show English translations only")
    }
}

private struct LiveListeningCard: View {
    let meters: LiveMeters
    let sourceName: String
    var isCompact: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            LiveSpectrumBars(meters: meters, isActive: true, barCount: isCompact ? 6 : 8, maxHeight: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text("Listening on \(sourceName)…")
                    .font(.system(size: isCompact ? 11.5 : 12.5, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                Text("Live words and speakers will appear as soon as speech begins.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .recessedWell(cornerRadius: 5)
    }
}

private struct EmptyTranscriptCard: View {
    var body: some View {
        HardwareEmptyWell(
            title: "NO SPEECH TRANSCRIBED",
            message: "Nothing was captured in this recording."
        )
    }
}

// MARK: - Wrapping Layout for Chips

private struct SpeakerWrapLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widestRow: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
            if x + size.width > maxWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            widestRow = max(widestRow, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, widestRow), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
