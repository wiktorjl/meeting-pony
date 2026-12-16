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

    @State private var editingSpeaker: SpeakerProfile?
    @State private var editingSegmentID: UUID?
    @State private var filteredSpeakerID: UUID?
    /// Auto-follow the live edge unless the user scrolls up to review earlier text.
    @State private var followLive = true
    @State private var userIsScrolling = false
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
                    .padding(.bottom, 10)

                    if let filteredID = filteredSpeakerID,
                       let filteredSpeaker = meeting.speaker(for: filteredID) {
                        SpeakerFilterNotice(speaker: filteredSpeaker) {
                            withAnimation(.easeOut(duration: 0.15)) {
                                filteredSpeakerID = nil
                            }
                        }
                        .padding(.bottom, 16)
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
                                englishOnly: controller.englishOnlyTranscript,
                                isTranslating: isLive && controller.isLiveTranslationEnabled
                            )
                            .id(segment.id)
                            .padding(.bottom, 6)
                        }

                        if isLive && !paused && filteredSpeakerID == nil {
                            LiveCaptionsSection(
                                captions: controller.liveCaptions,
                                meters: controller.meters,
                                sourceName: meeting.sourceName,
                                showPlaceholder: meeting.segments.isEmpty,
                                continuesLineOf: meeting.segments.last.map { ($0.speakerId, $0.source) },
                                englishOnly: controller.englishOnlyTranscript,
                                isTranslating: controller.isLiveTranslationEnabled,
                                onChange: {
                                    scrollToBottomIfFollowing(proxy)
                                }
                            )
                        }
                    }

                    Color.clear.frame(height: 24).id(Self.bottomID)
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 24)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .task(id: targetSegmentID) {
                guard let target = targetSegmentID else { return }
                defer { if targetSegmentID == target { targetSegmentID = nil } }
                guard meeting.segments.contains(where: { $0.id == target }) else { return }
                filteredSpeakerID = nil
                if isLive { followLive = false }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(target, anchor: UnitPoint(x: 0.5, y: 0.25))
                try? await Task.sleep(for: .seconds(3))
            }
            .onScrollPhaseChange { _, phase in
                userIsScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
            }
            .onScrollGeometryChange(for: TranscriptScrollMetrics.self) { geo in
                TranscriptScrollMetrics(
                    offsetY: geo.visibleRect.minY,
                    visibleMaxY: geo.visibleRect.maxY,
                    contentHeight: geo.contentSize.height
                )
            } action: { old, new in
                guard isLive else { return }
                let scrolledUp = new.offsetY < old.offsetY - 1.0
                let scrolledDown = new.offsetY > old.offsetY + 1.0
                let contentShrank = new.contentHeight < old.contentHeight - 0.5

                if scrolledUp && (!contentShrank || !new.isAtBottom) {
                    // User scrolled up via trackpad, mouse wheel, scrollbar, or keyboard — stop auto-scrolling.
                    if followLive { followLive = false }
                } else if scrolledDown && new.isAtBottom && !followLive {
                    // User scrolled back down to the live edge — resume auto-following.
                    followLive = true
                }
            }
            .onChange(of: meeting.id) { _, _ in
                filteredSpeakerID = nil
                followLive = true
            }
            .onChange(of: isLive) { _, live in
                if live { followLive = true }
            }
            .onChange(of: meeting.segments.count) { _, _ in
                scrollToBottomIfFollowing(proxy)
            }
            .onChange(of: meeting.segments.last?.text) { _, _ in
                scrollToBottomIfFollowing(proxy)
            }
            .overlay(alignment: .bottom) {
                if isLive && !paused && !followLive && editingSegmentID == nil {
                    Button {
                        followLive = true
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(Self.bottomID, anchor: .bottom)
                        }
                    } label: {
                        HStack(spacing: 7) {
                            PulsingRecordingDot(size: 5.5)
                            Text("Jump to Live")
                                .font(.callout.weight(.medium))
                            Image(systemName: "arrow.down")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: Capsule())
                        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.85), value: followLive)
        }
        .sheet(item: $editingSpeaker) { initial in
            if let speaker = meeting.speaker(for: initial.id) {
                SpeakerEditor(controller: controller, meetingID: meeting.id, speaker: speaker)
                    .padding(20)
                    .frame(width: 380)
            }
        }
    }

    private func suggestedName(for id: UUID) -> String? {
        guard let match = controller.recognition.match(for: id), match.kind == .suggested else { return nil }
        return controller.recognition.profile(match.profileID)?.name
    }

    private func scrollToBottomIfFollowing(_ proxy: ScrollViewProxy) {
        guard isLive && !paused && followLive && !userIsScrolling && editingSegmentID == nil else { return }
        proxy.scrollTo(Self.bottomID, anchor: .bottom)
    }

    private static let bottomID = "transcript-bottom"
}

private struct TranscriptScrollMetrics: Equatable {
    let offsetY: CGFloat
    let visibleMaxY: CGFloat
    let contentHeight: CGFloat

    var distanceFromBottom: CGFloat {
        max(0, contentHeight - visibleMaxY)
    }

    var isAtBottom: Bool {
        distanceFromBottom <= 24
    }
}

// MARK: - Meeting Document Header

private struct MeetingDocumentHeader: View {
    let meeting: MeetingRecord
    let isLive: Bool
    let meters: LiveMeters
    let allTags: [String]
    let activeTagFilter: String?
    @Binding var filteredSpeakerID: UUID?
    let onRenameMeeting: (String) -> Void
    let controller: MeetingController
    let onAddTags: (String) -> Void
    let onRemoveTag: (String) -> Void
    let onSelectTag: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFieldFocused: Bool

    private var totalTalkTime: TimeInterval {
        meeting.speakers.reduce(0) { $0 + $1.totalSpeakingSeconds }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                Label(meeting.sourceName, systemImage: meeting.sourceSymbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)
                    .help(meeting.sourceName)

                if isEditingTitle {
                    TextField("Meeting title", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 31, weight: .medium, design: .serif))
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
                            .font(.system(size: 31, weight: .medium, design: .serif))
                            .multilineTextAlignment(.leading)
                            .lineLimit(3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Rename recording")
                    .help("Rename recording")
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { recordingDetails }
                    VStack(alignment: .leading, spacing: 5) { recordingDetails }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.84))
            }
            .foregroundStyle(.white)
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 138, alignment: .leading)
            .background { RecordingCover() }
            .onChange(of: meeting.id) { _, _ in isEditingTitle = false }

            // Isolated live file/demo progress bar
            if isLive {
                LiveProgressStrip(meters: meters)
            }

            // Interactive Speaker Pills
            if !meeting.speakers.isEmpty {
                SpeakerWrapLayout(spacing: 7) {
                    ForEach(meeting.speakers) { speaker in
                        SpeakerPill(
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
                .padding(.top, 2)
            }

            // Interactive Tags Bar
            MeetingTagsBar(
                tags: meeting.tags,
                allTags: allTags,
                activeTagFilter: activeTagFilter,
                onAddTags: onAddTags,
                onRemoveTag: onRemoveTag,
                onSelectTag: onSelectTag
            )

            HStack(spacing: 10) {
                Text("Transcript")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Rectangle().fill(AppTheme.hairline(colorScheme)).frame(height: 1)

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
                            } else {
                                Image(systemName: "translate")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            Text(controller.isTranslatingMeeting ? "Translating…" : "Translate to English")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(AppTheme.brandAccent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(AppTheme.brandAccent.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isTranslatingMeeting)
                    .help("Translate this recording to English on-device")
                }
            }
            .padding(.top, 8)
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

    @ViewBuilder
    private var recordingDetails: some View {
        Text(meeting.createdAt.formatted(date: .abbreviated, time: .shortened))
        if let langID = meeting.languageIdentifier, !SupportedSpeechLanguage.isEnglishLocale(langID) {
            let short = SupportedSpeechLanguage.shortDisplayName(for: langID)
            let translated = meeting.translationTargetLanguage != nil || meeting.hasTranslations || (isLive && controller.isLiveTranslationEnabled)
            Label(translated ? "\(short) → English" : short, systemImage: translated ? "translate" : "globe")
        }
        if isLive && controller.phase.isPaused {
            Label("Recording paused", systemImage: "pause.circle")
        } else if isLive && controller.isAutomaticZoomRecording {
            Label("Recording Zoom automatically", systemImage: "record.circle")
        } else if isLive {
            Label("Recording live", systemImage: "record.circle")
        } else if meeting.durationSeconds > 0 {
            Label(meeting.formattedDuration, systemImage: "clock")
        }
    }

    private func commitTitle() {
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != meeting.title {
            onRenameMeeting(trimmed)
        }
        isEditingTitle = false
    }
}

/// Observes only `LiveMeters` to show file/demo import progress without re-rendering the transcript.
private struct LiveProgressStrip: View {
    @ObservedObject var meters: LiveMeters

    var body: some View {
        if let progress = meters.demoProgress {
            VStack(alignment: .leading, spacing: 4) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [AppTheme.brandAccent, Color(hex: "#8B5CF6")],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(6, geo.size.width * CGFloat(min(1, max(0, progress)))))
                    }
                }
                .frame(height: 3.5)
            }
            .padding(.top, 2)
        }
    }
}

// MARK: - Interactive Tags Bar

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
    @State private var isAddHovered = false

    private var suggestedTags: [String] {
        allTags.filter { existing in
            !tags.contains { $0.caseInsensitiveCompare(existing) == .orderedSame }
        }
    }

    var body: some View {
        SpeakerWrapLayout(spacing: 6) {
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
                        .font(.system(size: 10, weight: .semibold))
                    Text(tags.isEmpty ? "Add tag" : "Tag")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    isAddHovered ? AppTheme.hoverFill(colorScheme) : AppTheme.cardFill(colorScheme),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .onHover { isAddHovered = $0 }
            .help("Add tags to this recording")
            .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 11) {
                    HStack(spacing: 6) {
                        Image(systemName: "tag.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppTheme.brandAccent)
                        Text("Add Tags")
                            .font(.callout.weight(.semibold))
                    }

                    HStack(spacing: 6) {
                        TextField("e.g. standup, design, q4", text: $tagDraft)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 185)
                            .onSubmit(commitTag)

                        Button("Add", action: commitTag)
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.brandAccent)
                            .controlSize(.small)
                            .disabled(tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !suggestedTags.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("EXISTING TAGS")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .tracking(0.5)

                            SpeakerWrapLayout(spacing: 5) {
                                ForEach(suggestedTags.prefix(12), id: \.self) { tag in
                                    let color = TagStyle.color(for: tag)
                                    Button {
                                        onAddTags(tag)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "plus")
                                                .font(.system(size: 8.5, weight: .bold))
                                            Text(tag)
                                                .font(.caption2.weight(.medium))
                                        }
                                        .foregroundStyle(color)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(color.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(color.opacity(0.32), lineWidth: 1)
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

    private var color: Color { TagStyle.color(for: tag) }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                Text("#\(tag)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(color.opacity(colorScheme == .dark ? 0.95 : 0.88))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help(isFilterActive ? "Clear #\(tag) filter" : "Filter recordings by #\(tag)")

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(color.opacity(isHovered ? 0.85 : 0.55))
                    .frame(width: 13, height: 13)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Remove #\(tag)")
            .accessibilityLabel("Remove tag \(tag)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(
            color.opacity(isFilterActive ? (colorScheme == .dark ? 0.28 : 0.18) : (colorScheme == .dark ? 0.15 : 0.09)),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    color.opacity(isFilterActive ? 0.65 : (isHovered ? 0.42 : 0.25)),
                    lineWidth: 1
                )
        )
        .onHover { isHovered = $0 }
    }
}

// MARK: - Interactive Speaker Pill + Popover

private struct SpeakerPill: View {
    let speaker: SpeakerProfile
    let totalTalkTime: TimeInterval
    let isFiltered: Bool
    @ObservedObject var controller: MeetingController
    let meetingID: UUID
    let onToggleFilter: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showPopover = false
    @State private var isHovered = false
    private var shareRatio: Double {
        guard totalTalkTime > 0 else { return 0 }
        return min(1.0, max(0.0, speaker.totalSpeakingSeconds / totalTalkTime))
    }

    var body: some View {
        Button {
            showPopover = true
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(speaker.color)
                    .frame(width: 7, height: 7)

                Text(speaker.label)
                    .lineLimit(1)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)

                if let match = controller.recognition.match(for: speaker.id),
                   let profile = controller.recognition.profile(match.profileID) {
                    if match.kind == .suggested {
                        Text("Possibly \(profile.name)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Image(systemName: match.kind == .confirmed ? "checkmark.circle.fill" : "waveform")
                            .font(.caption)
                            .foregroundStyle(speaker.color)
                            .accessibilityLabel(match.kind == .confirmed ? "Confirmed voice" : "Recognized voice")
                    }
                }

                if totalTalkTime > 1 && speaker.totalSpeakingSeconds > 0 {
                    Text("\(Int((shareRatio * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isFiltered
                    ? speaker.color.opacity(colorScheme == .dark ? 0.26 : 0.16)
                    : (isHovered ? AppTheme.hoverFill(colorScheme) : AppTheme.cardFill(colorScheme)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isFiltered ? speaker.color.opacity(0.55) : AppTheme.hairline(colorScheme),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Manage voice, rename or filter by \(speaker.label)")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                SpeakerEditor(controller: controller, meetingID: meetingID, speaker: speaker)
                Divider()

                if speaker.totalSpeakingSeconds > 0 || speaker.segmentCount > 0 {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("\(speaker.segmentCount) \(speaker.segmentCount == 1 ? "turn" : "turns") · \(speaker.totalSpeakingSeconds.conciseSpeakingDuration)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if totalTalkTime > 0 {
                                Text("\(Int((shareRatio * 100).rounded()))%")
                                    .font(.caption.weight(.medium).monospacedDigit())
                                    .foregroundStyle(speaker.color)
                            }
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(speaker.color)
                                    .frame(width: max(4, geo.size.width * CGFloat(shareRatio)))
                            }
                        }
                        .frame(height: 4)
                    }
                }

                Divider()

                Button {
                    showPopover = false
                    onToggleFilter()
                } label: {
                    Label(
                        isFiltered ? "Show All Speakers" : "Filter Transcript to \(speaker.label)",
                        systemImage: isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                    )
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
            }
            .padding(14)
            .frame(width: 318)
        }
    }
}

private struct SpeakerFilterNotice: View {
    let speaker: SpeakerProfile
    let onClear: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(speaker.color).frame(width: 7, height: 7)
            Text("Showing only **\(speaker.label)**")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Show All", action: onClear)
                .font(.caption.weight(.medium))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Editorial Transcript Row

private struct SpeakerAvatar: View {
    let initials: String
    let color: Color

    var body: some View {
        Text(initials)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
            .frame(width: 30, height: 30)
            .background(color.opacity(0.20), in: Circle())
            .overlay { Circle().strokeBorder(color.opacity(0.34)) }
            .accessibilityHidden(true)
    }
}

private struct SpeakerHeader: View {
    let name: String
    let time: String?
    var showChevron: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if showChevron {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            if let time {
                Text(time)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 2)
            }
        }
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
    var isTranslating: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private var speakerColor: Color { speaker?.color ?? .accentColor }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SpeakerAvatar(initials: speaker?.initials ?? "?", color: speakerColor)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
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
                        SpeakerHeader(
                            name: speaker?.label ?? "Speaker",
                            time: segment.formattedTime,
                            showChevron: isHovered
                        )
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .help("Rename, remember a voice, or reassign this line")

                    if let suggestion, let speaker {
                        Button("Possibly \(suggestion)") { onRename(speaker) }
                            .buttonStyle(.link)
                            .font(.caption)
                            .lineLimit(1)
                            .help("Review this voice match")
                    }

                    Spacer()

                    if isHovered && editingSegmentID != segment.id {
                        Button(action: onCopy) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Copy this line")
                        .transition(.opacity)
                    }
                }

                EditableTranscriptText(controller: controller, meetingID: meetingID, segment: segment,
                                       query: searchQuery, editingSegmentID: $editingSegmentID,
                                       liveTail: liveTail, accentColor: speakerColor,
                                       englishOnly: englishOnly, isTranslating: isTranslating)
                    .foregroundStyle(.primary.opacity(0.92))

                if !englishOnly,
                   let translated = segment.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty,
                   translated != segment.text {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "translate")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(AppTheme.brandAccent.opacity(0.75))
                            .padding(.top, 3)
                        HighlightedTranscriptText(source: translated, query: searchQuery)
                            .font(.system(size: 13.5))
                            .lineSpacing(3.5)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isTarget ? speakerColor.opacity(0.16) : (isHovered ? AppTheme.hoverFill(colorScheme) : .clear))
        )
        .padding(.horizontal, -12)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Live Captions

/// Observes only `LiveCaptions`, so per-word updates re-render just the in-progress lines.
private struct LiveCaptionsSection: View {
    @ObservedObject var captions: LiveCaptions
    let meters: LiveMeters
    let sourceName: String
    let showPlaceholder: Bool
    /// Speaker/channel of the newest line; their live words render inside it instead of on a new line.
    let continuesLineOf: (speakerId: UUID, source: AudioChannelSource)?
    var englishOnly: Bool = false
    var isTranslating: Bool = false
    let onChange: () -> Void

    var body: some View {
        Group {
            if captions.items.isEmpty && showPlaceholder {
                LiveListeningCard(meters: meters, sourceName: sourceName)
                    .padding(.top, 8)
            }
            ForEach(captions.items.filter { c in
                !(c.speakerId == continuesLineOf?.speakerId && c.source == continuesLineOf?.source)
            }) { caption in
                let color = Color(hex: caption.colorHex)
                HStack(alignment: .top, spacing: 12) {
                    SpeakerAvatar(initials: SpeakerProfile.initials(for: caption.speakerLabel), color: color)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            SpeakerHeader(name: caption.speakerLabel, time: nil)
                            Text("live")
                                .font(.system(size: 9.5, weight: .semibold))
                                .textCase(.uppercase)
                                .foregroundStyle(.tertiary)
                        }
                        if englishOnly && isTranslating {
                            let dotSegment = Text(" ●").font(.system(size: 7)).foregroundStyle(color.opacity(0.6))
                            if let translated = caption.translatedText, !translated.isEmpty {
                                let liveSegment = Text(translated).foregroundStyle(.secondary)
                                Text("\(liveSegment)\(dotSegment)")
                                    .font(.system(size: 14.5))
                                    .lineSpacing(4.5)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                let pending = Text("Translating…").italic().foregroundStyle(.tertiary)
                                Text("\(pending)\(dotSegment)")
                                    .font(.system(size: 14.5))
                                    .lineSpacing(4.5)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            let liveSegment = Text(caption.text).foregroundStyle(.secondary)
                            let dotSegment = Text(" ●").font(.system(size: 7)).foregroundStyle(color.opacity(0.6))
                            Text("\(liveSegment)\(dotSegment)")
                                .font(.system(size: 14.5))
                                .lineSpacing(4.5)
                                .fixedSize(horizontal: false, vertical: true)

                            if let translated = caption.translatedText,
                               !translated.isEmpty,
                               translated != caption.text {
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: "translate")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(AppTheme.brandAccent.opacity(0.75))
                                        .padding(.top, 3)
                                    Text(translated)
                                        .font(.system(size: 13.5))
                                        .lineSpacing(3.5)
                                        .foregroundStyle(.secondary.opacity(0.85))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.top, 1)
                            }
                        }
                    }
                }
                .padding(.vertical, 10)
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
                Image(systemName: isOn ? "checkmark.circle.fill" : "translate")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("English Only")
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(isOn ? .white : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                isOn ? AnyShapeStyle(AppTheme.brandAccent) : AnyShapeStyle(AppTheme.cardFill(colorScheme)),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isOn ? Color.clear : AppTheme.hairline(colorScheme), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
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
                maxHeight: 22,
                barWidth: 2.6,
                spacing: 2.5,
                tint: AppTheme.brandAccent
            )
            .frame(width: 36)

            VStack(alignment: .leading, spacing: 3) {
                Text("Listening to \(sourceName)…")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Text("Speakers and live words will appear here as soon as someone talks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

private struct EmptyTranscriptCard: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.slash")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("No speech transcribed")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Nothing was picked up in this recording.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background(AppTheme.cardFill(colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1)
        )
    }
}

// MARK: - Wrapping Layout for Speaker Pills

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
