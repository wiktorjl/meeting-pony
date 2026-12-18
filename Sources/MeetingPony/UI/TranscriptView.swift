import AppKit
import SwiftUI

struct TranscriptView: View {
    @ObservedObject var controller: MeetingController
    let meeting: MeetingRecord
    /// True while this meeting is the one being recorded.
    let isLive: Bool
    @Binding var targetSegmentID: UUID?
    let onBrowseSpeaker: (UUID) -> Void
    var searchQuery: String = ""
    var activeTagFilter: String? = nil
    var onSelectTag: (String) -> Void = { _ in }
    var onToast: (String, String) -> Void = { _, _ in }

    @Environment(\.colorScheme) private var colorScheme
    @State private var editingSpeaker: SpeakerProfile?
    @State private var editingSegmentID: UUID?
    @State private var filteredSpeakerID: UUID?
    /// Auto-follow the live edge unless the user scrolls up to review earlier text.
    @State private var followLive = true
    @State private var userIsScrolling = false
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var lastProgrammaticScrollAt: Date = .distantPast
    private var paused: Bool { isLive && controller.phase.isPaused }

    private var displayedSegments: [TranscriptSegment] {
        guard let filteredSpeakerID else { return meeting.segments }
        return meeting.segments.filter { $0.speakerId == filteredSpeakerID }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    MeetingDocumentHeader(
                        meeting: meeting,
                        isLive: isLive,
                        meters: controller.meters,
                        allTags: controller.allTags,
                        activeTagFilter: activeTagFilter,
                        filteredSpeakerID: $filteredSpeakerID,
                        displayedTurnCount: displayedSegments.count,
                        onRenameMeeting: { newTitle in
                            controller.updateMeetingTitle(meetingID: meeting.id, newTitle: newTitle)
                        },
                        controller: controller,
                        onAddTags: { input in
                            controller.addTags(from: input, to: meeting.id)
                        },
                        onRemoveTag: { tag in
                            controller.removeTag(tag, from: meeting.id)
                        },
                        onSelectTag: onSelectTag
                    )
                    .padding(.bottom, 8)

                    if let filteredID = filteredSpeakerID,
                       let filteredSpeaker = meeting.speaker(for: filteredID) {
                        SpeakerFilterNotice(speaker: filteredSpeaker) {
                            withAnimation(.easeOut(duration: 0.15)) {
                                filteredSpeakerID = nil
                            }
                        }
                        .padding(.bottom, 10)
                    }

                    if meeting.segments.isEmpty && !isLive {
                        EmptyTranscriptCard()
                            .padding(.top, 4)
                    } else {
                        let liveTail = (isLive && !paused && filteredSpeakerID == nil) ? meeting.segments.last : nil
                        ForEach(displayedSegments) { segment in
                            TranscriptRow(
                                controller: controller,
                                meetingID: meeting.id,
                                segment: segment,
                                speaker: meeting.speaker(for: segment.speakerId),
                                allSpeakers: meeting.speakers,
                                suggestion: suggestedName(for: segment.speakerId),
                                isTarget: targetSegmentID == segment.id,
                                onBrowseSpeaker: onBrowseSpeaker,
                                liveTail: segment.id == liveTail?.id ? controller.liveCaptions : nil,
                                searchQuery: searchQuery,
                                editingSegmentID: $editingSegmentID,
                                onRename: { editingSpeaker = $0 },
                                onReassign: { newID in
                                    controller.reassignSegment(
                                        meetingID: meeting.id,
                                        segmentID: segment.id,
                                        newSpeakerID: newID
                                    )
                                },
                                onCopy: {
                                    let name = meeting.speaker(for: segment.speakerId)?.label ?? "Speaker"
                                    let copiedBody: String
                                    if controller.englishOnlyTranscript {
                                        copiedBody = segment.displayText(englishOnly: true)
                                    } else if let translated = segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                                              !translated.isEmpty, translated != segment.text {
                                        copiedBody = "\(segment.text)\n\(translated)"
                                    } else {
                                        copiedBody = segment.text
                                    }
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("[\(segment.formattedTime)] \(name): \(copiedBody)", forType: .string)
                                    onToast("doc.on.doc", "Copied line")
                                },
                                englishOnly: controller.englishOnlyTranscript
                            )
                            .id(segment.id)
                        }

                        if isLive && !paused && filteredSpeakerID == nil {
                            LiveCaptionsSection(
                                captions: controller.liveCaptions,
                                meters: controller.meters,
                                sourceName: meeting.sourceName,
                                showPlaceholder: meeting.segments.isEmpty,
                                continuesLineOf: meeting.segments.last.map { ($0.speakerId, $0.source) },
                                englishOnly: controller.englishOnlyTranscript,
                                onChange: {
                                    scrollToBottomIfFollowing(proxy)
                                }
                            )
                        }
                    }

                    Color.clear.frame(height: 24).id(Self.bottomID)
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition($scrollPosition)
            .background(AppTheme.chassis(colorScheme))
            .task(id: targetSegmentID) {
                guard let target = targetSegmentID else { return }
                defer { if targetSegmentID == target { targetSegmentID = nil } }
                guard meeting.segments.contains(where: { $0.id == target }) else { return }
                filteredSpeakerID = nil
                if isLive { followLive = false }
                await Task.yield()
                guard !Task.isCancelled else { return }
                lastProgrammaticScrollAt = Date()
                proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.25))
                try? await Task.sleep(for: .seconds(3))
            }
            .onScrollPhaseChange { _, phase in
                userIsScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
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
                let recentlyProgrammatic = Date().timeIntervalSince(lastProgrammaticScrollAt) < 0.35
                let scrolledUp = new.offsetY < old.offsetY - 1.0
                let scrolledDown = new.offsetY > old.offsetY + 1.0
                let contentChanged = abs(new.contentHeight - old.contentHeight) >= 1.0
                let contentGrew = new.contentHeight > old.contentHeight + 0.5
                let viewportShrank = new.visibleHeight < old.visibleHeight - 1.0

                if userIsScrolling && scrolledUp && !new.isAtBottom {
                    // Trackpad / scrollbar / drag scroll upward — pause auto-follow.
                    if followLive { followLive = false }
                } else if !recentlyProgrammatic && !contentChanged && !viewportShrank && new.offsetY < old.offsetY - 6.0 && !new.isAtBottom {
                    // Discrete mouse wheel or keyboard PageUp while content size didn't change — pause auto-follow.
                    if followLive { followLive = false }
                } else if !followLive && new.isAtBottom && (userIsScrolling || scrolledDown) {
                    // User scrolled back down to the live edge — resume auto-following.
                    followLive = true
                } else if followLive && !paused && !userIsScrolling && editingSegmentID == nil && !new.isAtBottom && (contentGrew || viewportShrank) {
                    // Content grew (new turn, wrapped line, translation, live captions) after layout — keep pinned to bottom.
                    scrollToBottom(proxy)
                }
            }
            .onAppear {
                if isLive && !paused {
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
                        HStack(spacing: 7) {
                            HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5.5, pulsing: true)
                            Text("JUMP TO LIVE")
                                .font(AppTheme.monoLabel(10, weight: .bold))
                                .tracking(0.6)
                                .foregroundStyle(AppTheme.oledInk)
                            Image(systemName: "arrow.down")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(AppTheme.signalOrange)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(AppTheme.oledBg(colorScheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: followLive)
        }
        .sheet(item: $editingSpeaker) { initial in
            if let speaker = meeting.speaker(for: initial.id) {
                SpeakerEditor(controller: controller, meetingID: meeting.id, speaker: speaker)
                    .padding(20)
                    .frame(width: 390)
                    .background(AppTheme.chassis(colorScheme))
            }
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
        guard isLive && !paused && followLive && !userIsScrolling && editingSegmentID == nil else { return }
        // Run after the current SwiftUI layout pass so newly added/wrapped lines are included in the bottom edge.
        DispatchQueue.main.async {
            guard isLive && !paused && followLive && !userIsScrolling && editingSegmentID == nil else { return }
            scrollToBottom(proxy)
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = false) {
        lastProgrammaticScrollAt = Date()
        if animated {
            withAnimation(.easeOut(duration: 0.22)) {
                scrollPosition.scrollTo(edge: .bottom)
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        } else {
            scrollPosition.scrollTo(edge: .bottom)
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        }
    }

    private static let bottomID = "transcript-bottom"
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

// MARK: - Recessed OLED Tape Deck Header + Multi-Track Strip

private struct MeetingDocumentHeader: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let meters: LiveMeters
    let allTags: [String]
    let activeTagFilter: String?
    @Binding var filteredSpeakerID: UUID?
    let displayedTurnCount: Int
    let onRenameMeeting: (String) -> Void
    let controller: MeetingController
    let onAddTags: (String) -> Void
    let onRemoveTag: (String) -> Void
    let onSelectTag: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFieldFocused: Bool

    private var paused: Bool { isLive && controller.phase.isPaused }

    private var totalTalkTime: TimeInterval {
        meeting.speakers.reduce(0) { $0 + $1.totalSpeakingSeconds }
    }

    private var telemetryLine: String {
        var parts = ["CH1: \(meeting.sourceName.uppercased())"]
        if let langID = meeting.languageIdentifier, !SupportedSpeechLanguage.isEnglishLocale(langID) {
            let short = SupportedSpeechLanguage.shortDisplayName(for: langID).uppercased()
            let translated = meeting.translationTargetLanguage != nil || meeting.hasTranslations || (isLive && controller.isLiveTranslationEnabled)
            parts.append(translated ? "TRNS: \(short)→EN" : "LANG: \(short)")
        }
        parts.append("48KHZ")
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Recessed Black OLED Tape Deck
            HStack(alignment: .center, spacing: 16) {
                TP7TapeReelView(isSpinning: isLive && !paused, size: 68)

                VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(telemetryLine)
                                .font(AppTheme.monoLabel(9, weight: .semibold))
                                .tracking(0.8)
                                .foregroundStyle(AppTheme.oledDim)
                                .lineLimit(1)
                                .help(meeting.sourceName)

                            if isEditingTitle {
                                TextField("Meeting title", text: $titleDraft)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(AppTheme.oledInk)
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
                                        .font(.system(size: 20, weight: .semibold))
                                        .tracking(-0.3)
                                        .foregroundStyle(AppTheme.oledInk)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(2)
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Rename recording")
                                .help("Click to rename recording")
                            }
                        }

                        Spacer(minLength: 8)

                        VStack(alignment: .trailing, spacing: 4) {
                            oledStatusBadge
                            VectorPonyMascot(isTrotting: isLive && !paused)
                        }
                    }

                    Rectangle()
                        .fill(Color(hex: "#1E1E24"))
                        .frame(height: 1)

                    HStack(alignment: .bottom, spacing: 14) {
                        if isLive {
                            LiveOLEDClock(meters: meters, paused: paused)
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(meeting.durationSeconds > 0 ? meeting.formattedDuration : "00:00")
                                    .font(AppTheme.monoLabel(19, weight: .semibold))
                                    .foregroundStyle(AppTheme.oledInk)
                                Text(meeting.createdAt.formatted(date: .abbreviated, time: .shortened).uppercased())
                                    .font(AppTheme.monoLabel(9, weight: .medium))
                                    .foregroundStyle(AppTheme.oledDim)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 8)

                        DualChannelVUMeter(meters: meters, isLive: isLive, isPaused: paused)
                            .frame(maxWidth: 168)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.oledBg(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
            )
            .onChange(of: meeting.id) { _, _ in isEditingTitle = false }

            // Isolated live file/demo progress bar
            if isLive {
                LiveProgressStrip(meters: meters)
            }

            // OP-1 Multi-Track Diarization Tape Strip
            if !meeting.speakers.isEmpty {
                DiarizationTapeBar(
                    meeting: meeting,
                    filteredSpeakerID: $filteredSpeakerID
                )

                // Numbered Channel Strip Speaker Pads
                SpeakerWrapLayout(spacing: 6) {
                    ForEach(Array(meeting.speakers.enumerated()), id: \.element.id) { index, speaker in
                        SpeakerChannelPad(
                            channelNumber: index + 1,
                            speaker: speaker,
                            totalTalkTime: totalTalkTime,
                            isFiltered: filteredSpeakerID == speaker.id,
                            controller: controller,
                            meetingID: meeting.id,
                            onToggleFilter: {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    filteredSpeakerID = (filteredSpeakerID == speaker.id) ? nil : speaker.id
                                }
                            }
                        )
                    }
                }
            }

            // Interactive Dymo Tags Bar
            MeetingTagsBar(
                tags: meeting.tags,
                allTags: allTags,
                activeTagFilter: activeTagFilter,
                onAddTags: onAddTags,
                onRemoveTag: onRemoveTag,
                onSelectTag: onSelectTag
            )

            // Timecode Log Header
            HStack(spacing: 9) {
                Text("TIMECODE LOG")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(1.1)
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                    .accessibilityAddTraits(.isHeader)

                Rectangle()
                    .fill(AppTheme.hairline(colorScheme))
                    .frame(height: 1)

                Text(String(format: "%02d %@", displayedTurnCount, displayedTurnCount == 1 ? "TURN" : "TURNS"))
                    .font(AppTheme.monoLabel(9, weight: .semibold))
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))

                if showEnglishOnlyControl {
                    EnglishOnlyTogglePill(isOn: Binding(
                        get: { controller.englishOnlyTranscript },
                        set: { controller.englishOnlyTranscript = $0 }
                    ))
                }

                if canOfferTranslateButton {
                    Button {
                        Task { await controller.translateUntranslatedSegments(in: meeting.id) }
                    } label: {
                        HStack(spacing: 4) {
                            if controller.isTranslatingMeeting {
                                ProgressView().controlSize(.mini)
                            }
                            Text(controller.isTranslatingMeeting ? "TRANSLATING…" : "TRNS → EN")
                                .font(AppTheme.monoLabel(9, weight: .bold))
                                .tracking(0.5)
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 3))
                    .disabled(controller.isTranslatingMeeting)
                    .help("Translate this recording to English on-device")
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private var oledStatusBadge: some View {
        if isLive && paused {
            HStack(spacing: 4) {
                HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 4.5)
                Text("PAUSE")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.ledAmber)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(AppTheme.ledAmber.opacity(0.16), in: RoundedRectangle(cornerRadius: 2.5))
            .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(AppTheme.ledAmber.opacity(0.45), lineWidth: 0.75))
        } else if isLive {
            HStack(spacing: 4) {
                HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 4.5, pulsing: true)
                Text(controller.isAutomaticZoomRecording ? "AUTO REC" : "REC")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.signalOrange)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(AppTheme.signalOrange.opacity(0.20), in: RoundedRectangle(cornerRadius: 2.5))
            .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(AppTheme.signalOrange.opacity(0.5), lineWidth: 0.75))
        } else {
            Text("ARCHIVED")
                .font(AppTheme.monoLabel(8.5, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(AppTheme.oledDim)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 2.5))
        }
    }

    private var showEnglishOnlyControl: Bool {
        meeting.hasTranslations
            || meeting.translationTargetLanguage != nil
            || (isLive && controller.isLiveTranslationEnabled)
    }

    private var canOfferTranslateButton: Bool {
        guard !isLive,
              let langID = meeting.languageIdentifier,
              !SupportedSpeechLanguage.isEnglishLocale(langID),
              !meeting.segments.isEmpty else { return false }
        return meeting.segments.contains { !$0.hasTranslation }
    }

    private func commitTitle() {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != meeting.title {
            onRenameMeeting(trimmed)
        }
        isEditingTitle = false
    }
}

/// 20 Hz isolated OLED live timecode counter (`00:24.4`).
private struct LiveOLEDClock: View {
    @ObservedObject var meters: LiveMeters
    let paused: Bool

    var body: some View {
        let total = max(0, meters.elapsedSeconds)
        let whole = Int(total)
        let h = whole / 3600
        let m = (whole % 3600) / 60
        let s = whole % 60
        let tenths = Int((total - Double(whole)) * 10)
        let mainStr = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)

        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(mainStr)
                .font(AppTheme.monoLabel(19, weight: .semibold))
                .foregroundStyle(AppTheme.oledInk)
            Text(paused ? " HOLD" : ".\(tenths)")
                .font(AppTheme.monoLabel(10.5, weight: .semibold))
                .foregroundStyle(paused ? AppTheme.ledAmber : AppTheme.oledDim)
        }
    }
}

/// OP-1 style multi-track speaker timeline bar showing who spoke across the tape.
private struct DiarizationTapeBar: View {
    let meeting: MeetingRecord
    @Binding var filteredSpeakerID: UUID?
    @Environment(\.colorScheme) private var colorScheme

    private var blocks: [(id: UUID, speakerID: UUID, color: Color, weight: CGFloat)] {
        if !meeting.segments.isEmpty {
            let speakerColors = Dictionary(uniqueKeysWithValues: meeting.speakers.map { ($0.id, $0.color) })
            return meeting.segments.prefix(64).map { seg in
                let dur = max(1.0, seg.endTime - seg.startTime)
                let col = speakerColors[seg.speakerId] ?? AppTheme.encoderGrey
                return (id: seg.id, speakerID: seg.speakerId, color: col, weight: CGFloat(dur))
            }
        }
        return meeting.speakers.map { sp in
            (id: sp.id, speakerID: sp.id, color: sp.color, weight: CGFloat(max(1.0, sp.totalSpeakingSeconds)))
        }
    }

    private var soloLabel: String {
        if let id = filteredSpeakerID, let sp = meeting.speaker(for: id) {
            return "SOLO: \(sp.label.uppercased())"
        }
        return "ALL CHANNELS"
    }

    var body: some View {
        let items = blocks
        let totalWeight = max(1, items.reduce(0) { $0 + $1.weight })

        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(meeting.speakers.count)-TRK DIARIZATION TAPE")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                Spacer()
                Text(soloLabel)
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(filteredSpeakerID != nil ? AppTheme.signalOrange : AppTheme.inkTertiary(colorScheme))
            }

            GeometryReader { geo in
                let spacing: CGFloat = 1.5
                let usableWidth = max(1, geo.size.width - spacing * CGFloat(max(0, items.count - 1)))
                HStack(spacing: spacing) {
                    ForEach(items, id: \.id) { item in
                        let dimmed = filteredSpeakerID != nil && filteredSpeakerID != item.speakerID
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(item.color.opacity(dimmed ? 0.16 : 0.92))
                            .frame(width: max(3, usableWidth * (item.weight / totalWeight)))
                            .onTapGesture {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    filteredSpeakerID = (filteredSpeakerID == item.speakerID) ? nil : item.speakerID
                                }
                            }
                    }
                }
            }
            .frame(height: 11)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

/// Observes only `LiveMeters` to show file/demo import progress without re-rendering the transcript.
private struct LiveProgressStrip: View {
    @ObservedObject var meters: LiveMeters
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let progress = meters.demoProgress {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(AppTheme.well(colorScheme))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(AppTheme.signalOrange)
                        .frame(width: max(6, geo.size.width * CGFloat(min(1, max(0, progress)))))
                }
            }
            .frame(height: 4)
        }
    }
}

// MARK: - Interactive Dymo Tags Bar

private struct MeetingTagsBar: View {
    let tags: [String]
    let allTags: [String]
    let activeTagFilter: String?
    let onAddTags: (String) -> Void
    let onRemoveTag: (String) -> Void
    let onSelectTag: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showAddPopover = false
    @State private var tagDraft = ""

    private var suggestedTags: [String] {
        allTags.filter { existing in
            !tags.contains { $0.caseInsensitiveCompare(existing) == .orderedSame }
        }
    }

    var body: some View {
        SpeakerWrapLayout(spacing: 5) {
            ForEach(tags, id: \.self) { tag in
                MeetingTagChip(
                    tag: tag,
                    isFilterActive: activeTagFilter?.caseInsensitiveCompare(tag) == .orderedSame,
                    onSelect: { onSelectTag(tag) },
                    onRemove: { onRemoveTag(tag) }
                )
            }

            Button {
                tagDraft = ""
                showAddPopover = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: tags.isEmpty ? "tag" : "plus")
                        .font(.system(size: 9, weight: .bold))
                    Text(tags.isEmpty ? "ADD TAG" : "TAG")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .tracking(0.5)
                }
                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 3))
            .help("Add tags to this recording")
            .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5)
                        Text("ADD TAPE TAGS")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .tracking(0.7)
                    }

                    HStack(spacing: 6) {
                        TextField("e.g. standup, design, q4", text: $tagDraft)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 185)
                            .onSubmit(commitTag)

                        Button("Add", action: commitTag)
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.signalOrange)
                            .controlSize(.small)
                            .disabled(tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !suggestedTags.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("EXISTING TAGS")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                                .tracking(0.7)

                            SpeakerWrapLayout(spacing: 5) {
                                ForEach(suggestedTags.prefix(12), id: \.self) { tag in
                                    Button {
                                        onAddTags(tag)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "plus")
                                                .font(.system(size: 8, weight: .bold))
                                            Text(tag.uppercased())
                                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                        }
                                        .foregroundStyle(AppTheme.ink(colorScheme))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3.5)
                                        .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 2.5))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 2.5)
                                                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .frame(maxWidth: 245, alignment: .leading)
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    private func commitTag() {
        let trimmed = tagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAddTags(trimmed)
        tagDraft = ""
        showAddPopover = false
    }
}

private struct MeetingTagChip: View {
    let tag: String
    let isFilterActive: Bool
    let onSelect: () -> Void
    let onRemove: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                Text("#\(tag.uppercased())")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(isFilterActive ? AppTheme.dymoActiveFg(colorScheme) : AppTheme.ink(colorScheme))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(isFilterActive ? "Clear #\(tag) filter" : "Filter recordings by #\(tag)")

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(isFilterActive ? AppTheme.dymoActiveFg(colorScheme).opacity(0.7) : AppTheme.inkTertiary(colorScheme))
                    .frame(width: 13, height: 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove #\(tag)")
            .accessibilityLabel("Remove tag \(tag)")
        }
        .padding(.leading, 7)
        .padding(.trailing, 5)
        .padding(.vertical, 3.5)
        .background(
            isFilterActive ? AppTheme.dymoActiveBg(colorScheme) : AppTheme.keyFill(colorScheme),
            in: RoundedRectangle(cornerRadius: 2.5, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                .strokeBorder(
                    isFilterActive ? AppTheme.dymoActiveBg(colorScheme) : (isHovered ? AppTheme.signalOrange : AppTheme.keyBorder(colorScheme)),
                    lineWidth: 1
                )
        )
        .onHover { isHovered = $0 }
    }
}

// MARK: - Channel Strip Speaker Pad + Popover

private struct SpeakerChannelPad: View {
    let channelNumber: Int
    let speaker: SpeakerProfile
    let totalTalkTime: TimeInterval
    let isFiltered: Bool
    @ObservedObject var controller: MeetingController
    let meetingID: UUID
    let onToggleFilter: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showPopover = false

    private var shareRatio: Double {
        guard totalTalkTime > 0 else { return 0 }
        return min(1.0, max(0.0, speaker.totalSpeakingSeconds / totalTalkTime))
    }

    var body: some View {
        Button {
            showPopover = true
        } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(speaker.color)
                    .frame(width: 7, height: 7)

                Text(String(format: "%02d", channelNumber))
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))

                Text(speaker.label.uppercased())
                    .lineLimit(1)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.ink(colorScheme))

                if let match = controller.recognition.match(for: speaker.id),
                   let profile = controller.recognition.profile(match.profileID) {
                    if match.kind == .suggested {
                        Text("ID? \(profile.name.uppercased())")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.ledAmber)
                            .lineLimit(1)
                    } else {
                        Text("MEM")
                            .font(AppTheme.monoLabel(7.5, weight: .bold))
                            .foregroundStyle(speaker.color)
                            .accessibilityLabel(match.kind == .confirmed ? "Confirmed voice" : "Recognized voice")
                    }
                }

                if totalTalkTime > 1 && speaker.totalSpeakingSeconds > 0 {
                    Text("\(Int((shareRatio * 100).rounded()))%")
                        .font(AppTheme.monoLabel(9, weight: .medium))
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                }

                if isFiltered {
                    Text("SOLO")
                        .font(AppTheme.monoLabel(7.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(AppTheme.signalOrange, in: RoundedRectangle(cornerRadius: 2))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isFiltered ? .active : .standard))
        .help("Manage voice, rename or SOLO filter \(speaker.label)")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                SpeakerEditor(controller: controller, meetingID: meetingID, speaker: speaker)
                Divider()

                if speaker.totalSpeakingSeconds > 0 || speaker.segmentCount > 0 {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("\(speaker.segmentCount) \(speaker.segmentCount == 1 ? "TURN" : "TURNS") · \(speaker.totalSpeakingSeconds.conciseSpeakingDuration.uppercased())")
                                .font(AppTheme.monoLabel(9.5, weight: .semibold))
                                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            Spacer()
                            if totalTalkTime > 0 {
                                Text("\(Int((shareRatio * 100).rounded()))%")
                                    .font(AppTheme.monoLabel(10, weight: .bold))
                                    .foregroundStyle(speaker.color)
                            }
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1.5).fill(AppTheme.well(colorScheme))
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(speaker.color)
                                    .frame(width: max(4, geo.size.width * CGFloat(shareRatio)))
                            }
                        }
                        .frame(height: 5)
                    }
                }

                Divider()

                Button {
                    showPopover = false
                    onToggleFilter()
                } label: {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.signalOrange, isOn: isFiltered, size: 5)
                        Text(isFiltered ? "CLEAR SOLO FILTER" : "SOLO \(speaker.label.uppercased()) IN LOG")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.5)
                        Spacer()
                    }
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: isFiltered ? .active : .standard))
            }
            .padding(14)
            .frame(width: 324)
        }
    }
}

private struct SpeakerFilterNotice: View {
    let speaker: SpeakerProfile
    let onClear: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).fill(speaker.color).frame(width: 7, height: 7)
            Text("SOLO CHANNEL: \(speaker.label.uppercased())")
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(AppTheme.ink(colorScheme))
            Spacer()
            Button {
                onClear()
            } label: {
                Text("ALL CHANNELS")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(AppTheme.selectedChipFill(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.signalOrange.opacity(0.45), lineWidth: 1)
        )
    }
}

// MARK: - Timecode Log Transcript Row

private struct SpeakerSquareBadge: View {
    let initials: String
    let color: Color

    var body: some View {
        Text(initials)
            .font(AppTheme.monoLabel(9.5, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(color, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct TranscriptRow: View {
    let controller: MeetingController
    let meetingID: UUID
    let segment: TranscriptSegment
    let speaker: SpeakerProfile?
    let allSpeakers: [SpeakerProfile]
    let suggestion: String?
    let isTarget: Bool
    let onBrowseSpeaker: (UUID) -> Void
    /// Set on the newest line while recording, so the same speaker's live words show inline.
    var liveTail: LiveCaptions? = nil
    var searchQuery: String = ""
    @Binding var editingSegmentID: UUID?
    let onRename: (SpeakerProfile) -> Void
    let onReassign: (UUID) -> Void
    let onCopy: () -> Void
    var englishOnly: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var speakerColor: Color { speaker?.color ?? AppTheme.signalOrange }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Monospaced Timecode Gutter
            Text(segment.formattedTime)
                .font(AppTheme.monoLabel(10, weight: .medium))
                .foregroundStyle(isTarget ? AppTheme.signalOrange : AppTheme.inkTertiary(colorScheme))
                .frame(width: 44, alignment: .leading)
                .padding(.top, 4)

            // Sharp Encoder Square Badge
            SpeakerSquareBadge(initials: speaker?.initials ?? "?", color: speakerColor)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Menu {
                        if let speaker {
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
                                ForEach(allSpeakers.filter { $0.id != speaker?.id }) { sp in
                                    Button(sp.label) { onReassign(sp.id) }
                                }
                            } label: {
                                Label("This Line Was Said By", systemImage: "person.2")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(speaker?.label ?? "Speaker")
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(AppTheme.ink(colorScheme))
                                .lineLimit(1)

                            if isHovered {
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                            }
                        }
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .help("Rename, remember a voice, or reassign this line")

                    if speaker?.isLocalUser == true {
                        microChip("MIC")
                    } else if speaker?.profileLink?.profileID != nil {
                        microChip("MEM")
                    }

                    if let suggestion, let speaker {
                        Button {
                            onRename(speaker)
                        } label: {
                            Text("ID? \(suggestion.uppercased())")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.ledAmber)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(AppTheme.ledAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 2.5))
                                .overlay(RoundedRectangle(cornerRadius: 2.5).strokeBorder(AppTheme.ledAmber.opacity(0.45), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .lineLimit(1)
                        .help("Review this voice match")
                    }

                    Spacer()

                    if isHovered && editingSegmentID != segment.id {
                        Button(action: onCopy) {
                            Text("COPY")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(AppTheme.keyFill(colorScheme), in: RoundedRectangle(cornerRadius: 3))
                                .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(AppTheme.keyBorder(colorScheme), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help("Copy this line")
                        .transition(.opacity)
                    }
                }

                EditableTranscriptText(controller: controller, meetingID: meetingID, segment: segment,
                                       query: searchQuery, editingSegmentID: $editingSegmentID,
                                       liveTail: liveTail, accentColor: speakerColor,
                                       englishOnly: englishOnly)
                    .foregroundStyle(AppTheme.ink(colorScheme).opacity(0.88))

                if !englishOnly,
                   let translated = segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty,
                   translated != segment.text {
                    HStack(alignment: .top, spacing: 6) {
                        Text("TRNS ▸")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                            .padding(.top, 2.5)
                        HighlightedTranscriptText(source: translated, query: searchQuery)
                            .font(.system(size: 13))
                            .lineSpacing(3.5)
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .background(
            isTarget
                ? AppTheme.selectedChipFill(colorScheme)
                : (isHovered ? AppTheme.hoverFill(colorScheme) : Color.clear)
        )
        .overlay(alignment: .leading) {
            if isTarget {
                Rectangle()
                    .fill(AppTheme.signalOrange)
                    .frame(width: 2.5)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppTheme.hairlineSoft(colorScheme))
                .frame(height: 1)
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.1)) {
                isHovered = hovering
            }
        }
    }

    private func microChip(_ label: String) -> some View {
        Text(label)
            .font(AppTheme.monoLabel(7.5, weight: .bold))
            .tracking(0.5)
            .foregroundStyle(AppTheme.inkTertiary(colorScheme))
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 0.75)
            )
    }
}

// MARK: - Live Captions (OLED Buffer Style)

/// Observes only `LiveCaptions`, so per-word updates re-render just the in-progress lines.
private struct LiveCaptionsSection: View {
    @ObservedObject var captions: LiveCaptions
    let meters: LiveMeters
    let sourceName: String
    let showPlaceholder: Bool
    /// Speaker/channel of the newest line; their live words render inside it instead of on a new line.
    let continuesLineOf: (speakerId: UUID, source: AudioChannelSource)?
    var englishOnly: Bool = false
    let onChange: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if captions.items.isEmpty && showPlaceholder {
                LiveListeningCard(meters: meters, sourceName: sourceName)
                    .padding(.top, 10)
            }
            ForEach(captions.items.filter { c in
                !(c.speakerId == continuesLineOf?.speakerId && c.source == continuesLineOf?.source)
            }) { caption in
                let color = Color(hex: caption.colorHex)
                HStack(alignment: .top, spacing: 10) {
                    Text("LIVE")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .frame(width: 44, alignment: .leading)
                        .padding(.top, 4)

                    SpeakerSquareBadge(
                        initials: caption.isProvisional ? ".." : SpeakerProfile.initials(for: caption.speakerLabel),
                        color: color
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(caption.isProvisional ? "Identifying speaker" : caption.speakerLabel)
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(AppTheme.ink(colorScheme))

                            Text(caption.isProvisional ? "LOCKING ID…" : "STREAMING")
                                .font(AppTheme.monoLabel(8, weight: .bold))
                                .tracking(0.5)
                                .foregroundStyle(caption.isProvisional ? AppTheme.ledAmber : AppTheme.signalOrange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 2)
                                        .strokeBorder((caption.isProvisional ? AppTheme.ledAmber : AppTheme.signalOrange).opacity(0.45), lineWidth: 0.75)
                                )
                        }

                        let cursorSegment = Text(" ▌").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(AppTheme.signalOrange)
                        if let text = caption.displayText(englishOnly: englishOnly) {
                            let liveSegment = Text(text).foregroundStyle(AppTheme.ink(colorScheme))
                            Text("\(liveSegment)\(cursorSegment)")
                                .font(.system(size: 13.5))
                                .lineSpacing(4.0)
                                .fixedSize(horizontal: false, vertical: true)

                            if !englishOnly, let translated = caption.translatedText,
                               !translated.isEmpty,
                               translated != caption.text {
                                HStack(alignment: .top, spacing: 6) {
                                    Text("TRNS ▸")
                                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                                        .foregroundStyle(AppTheme.signalOrange)
                                        .padding(.top, 2.5)
                                    Text(translated)
                                        .font(.system(size: 13))
                                        .lineSpacing(3.5)
                                        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.top, 1)
                            }
                        } else {
                            let pending = Text("Translating…").italic().foregroundStyle(AppTheme.inkTertiary(colorScheme))
                            Text("\(pending)\(cursorSegment)")
                                .font(.system(size: 13.5))
                                .lineSpacing(4.0)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(AppTheme.hairlineSoft(colorScheme))
                        .frame(height: 1)
                }
                .id("live-\(caption.id)")
            }
        }
        .onChange(of: captions.items) { _, _ in onChange() }
    }
}

private struct EnglishOnlyTogglePill: View {
    @Binding var isOn: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                HardwareLED(color: AppTheme.signalOrange, isOn: isOn, size: 4.5)
                Text("EN ONLY")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .tracking(0.5)
            }
            .foregroundStyle(isOn ? AppTheme.signalOrange : AppTheme.inkSecondary(colorScheme))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
        }
        .buttonStyle(HardwareKeyButtonStyle(variant: isOn ? .active : .standard, cornerRadius: 3))
        .help(isOn ? "Showing English translations only — click to also show original language" : "Show English translations only")
    }
}

private struct LiveListeningCard: View {
    let meters: LiveMeters
    let sourceName: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 14) {
            LiveWaveformBars(
                meters: meters,
                barCount: 7,
                maxHeight: 20,
                barWidth: 2.6,
                spacing: 2.5,
                tint: AppTheme.signalOrange
            )
            .frame(width: 36)

            VStack(alignment: .leading, spacing: 3) {
                Text("LISTENING ON \(sourceName.uppercased())…")
                    .font(AppTheme.monoLabel(10, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(AppTheme.ink(colorScheme))
                Text("Speakers and live words will appear in the log as soon as speech begins.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

private struct EmptyTranscriptCard: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 7) {
            Text("NO SIGNAL CAPTURED")
                .font(AppTheme.monoLabel(10, weight: .bold))
                .tracking(1.0)
                .foregroundStyle(AppTheme.inkTertiary(colorScheme))
            Text("Nothing was transcribed in this recording.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary(colorScheme))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Wrapping Layout for Speaker Channel Pads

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
