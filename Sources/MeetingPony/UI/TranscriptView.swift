import SwiftUI

struct TranscriptView: View {
    @ObservedObject var controller: MeetingController
    let meeting: MeetingRecord

    @State private var editingTitle: String = ""
    @State private var isEditingTitle = false
    @State private var renamingSpeaker: SpeakerProfile? = nil
    @State private var renameDraft: String = ""
    /// Auto-follow the live edge unless the user scrolls up to review earlier text.
    @State private var followLive = true
    @State private var userIsScrolling = false

    private var filteredSegments: [TranscriptSegment] {
        meeting.segments.filter { seg in
            if let spFilter = controller.filterSpeakerID, seg.speakerId != spFilter {
                return false
            }
            if !controller.searchText.isEmpty {
                let q = controller.searchText.lowercased()
                let speakerName = meeting.speaker(for: seg.speakerId)?.label.lowercased() ?? ""
                return seg.text.lowercased().contains(q) || speakerName.contains(q)
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Meeting Header
            meetingHeader
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.bar)

            Divider()

            // Speaker filter & search bar (shown once we have content)
            if !meeting.segments.isEmpty || controller.phase.isRecording {
                filterBar
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                Divider()
            }

            // Transcript Scroll Feed
            if meeting.segments.isEmpty && !controller.phase.isRecording {
                emptyTranscriptState
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            // While recording, the speaker's in-progress words continue inside their latest bubble
                            let liveTail = controller.phase.isRecording ? meeting.segments.last : nil
                            ForEach(filteredSegments) { segment in
                                let speaker = meeting.speaker(for: segment.speakerId)
                                TranscriptRowView(
                                    segment: segment,
                                    speaker: speaker,
                                    allSpeakers: meeting.speakers,
                                    liveTail: segment.id == liveTail?.id ? controller.liveCaptions : nil,
                                    onRenameSpeaker: { sp in
                                        renamingSpeaker = sp
                                        renameDraft = sp.label
                                    },
                                    onReassignSpeaker: { newSpeakerID in
                                        controller.reassignSegment(
                                            meetingID: meeting.id,
                                            segmentID: segment.id,
                                            newSpeakerID: newSpeakerID
                                        )
                                    }
                                )
                                .id(segment.id)
                            }

                            // Live in-progress bubbles (isolated observable: only this section re-renders per word)
                            if controller.phase.isRecording {
                                LiveCaptionsSection(
                                    captions: controller.liveCaptions,
                                    showPlaceholder: meeting.segments.isEmpty,
                                    continuesBubbleOf: meeting.segments.last.map { ($0.speakerId, $0.source) },
                                    onChange: {
                                        if followLive { proxy.scrollTo("transcript-bottom", anchor: .bottom) }
                                    }
                                )
                            }

                            Color.clear
                                .frame(height: 12)
                                .id("transcript-bottom")
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                    }
                    .onScrollPhaseChange { _, newPhase in
                        userIsScrolling = newPhase == .interacting || newPhase == .tracking
                    }
                    .onScrollGeometryChange(for: Bool.self) { geo in
                        geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 60
                    } action: { _, nearBottom in
                        // Only user-driven scrolling changes follow mode; content growth never does
                        if userIsScrolling { followLive = nearBottom }
                    }
                    .onChange(of: meeting.segments.count) { _, _ in
                        if followLive { proxy.scrollTo("transcript-bottom", anchor: .bottom) }
                    }
                    .onChange(of: meeting.segments.last?.text) { _, _ in
                        if followLive { proxy.scrollTo("transcript-bottom", anchor: .bottom) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !followLive && controller.phase.isRecording {
                            Button {
                                followLive = true
                                proxy.scrollTo("transcript-bottom", anchor: .bottom)
                            } label: {
                                Label("Jump to live", systemImage: "arrow.down.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .padding(14)
                        }
                    }
                }
            }

            // Always-visible Live Listening & Audio Level Feedback Bar while recording
            if controller.phase.isRecording {
                Divider()
                LiveListeningFooterBar(
                    meters: controller.meters,
                    captions: controller.liveCaptions,
                    isRemoteActive: controller.isRemoteTapActive,
                    isMicActive: controller.isMicCaptureActive,
                    segmentCount: meeting.segments.count,
                    speakerCount: meeting.speakers.count
                )
            }
        }
        .sheet(item: $renamingSpeaker) { sp in
            RenameSpeakerSheet(
                speaker: sp,
                draftName: $renameDraft,
                onSave: {
                    controller.renameSpeaker(meetingID: meeting.id, speakerID: sp.id, newLabel: renameDraft)
                    renamingSpeaker = nil
                },
                onCancel: {
                    renamingSpeaker = nil
                }
            )
        }
    }

    // MARK: - Subviews

    private var meetingHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if isEditingTitle {
                    TextField("Meeting title", text: $editingTitle, onCommit: {
                        if !editingTitle.trimmingCharacters(in: .whitespaces).isEmpty {
                            controller.updateMeetingTitle(meetingID: meeting.id, newTitle: editingTitle)
                        }
                        isEditingTitle = false
                    })
                    .textFieldStyle(.roundedBorder)
                    .font(.headline)
                    .frame(maxWidth: 340)
                } else {
                    HStack(spacing: 6) {
                        Text(meeting.title)
                            .font(.title3.weight(.semibold))
                            .lineLimit(1)
                        Button {
                            editingTitle = meeting.title
                            isEditingTitle = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Rename meeting")
                    }
                }

                HStack(spacing: 10) {
                    Label(meeting.sourceName, systemImage: "waveform.circle")
                    Text("•")
                    Label(meeting.formattedDuration, systemImage: "clock")
                    if !meeting.speakers.isEmpty {
                        Text("•")
                        Label("\(meeting.speakers.count) \(meeting.speakers.count == 1 ? "speaker" : "speakers")", systemImage: "person.2.fill")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 8) {
                Button {
                    controller.copyMarkdownToClipboard(meeting: meeting)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(meeting.segments.isEmpty)

                Button {
                    controller.exportMarkdownFile(meeting: meeting)
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(meeting.segments.isEmpty)

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        controller.showInspector.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Toggle Summary & Speakers Inspector")
            }
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Search transcript…", text: $controller.searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !controller.searchText.isEmpty {
                    Button {
                        controller.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .frame(maxWidth: 240)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    FilterChip(
                        title: "All (\(meeting.segments.count))",
                        color: .secondary,
                        isSelected: controller.filterSpeakerID == nil
                    ) {
                        controller.filterSpeakerID = nil
                    }

                    ForEach(meeting.speakers) { sp in
                        FilterChip(
                            title: sp.label,
                            color: sp.color,
                            isSelected: controller.filterSpeakerID == sp.id
                        ) {
                            controller.filterSpeakerID = (controller.filterSpeakerID == sp.id) ? nil : sp.id
                        }
                    }
                }
            }
        }
    }

    private var emptyTranscriptState: some View {
        VStack(spacing: 18) {
            Spacer()

            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 76, height: 76)
                Image(systemName: controller.phase.isRecording ? "waveform.badge.mic" : "ear.and.waveform")
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(spacing: 6) {
                Text(controller.phase.isRecording ? "Listening for speech…" : "Ready to transcribe your call")
                    .font(.title3.weight(.semibold))
                Text(
                    controller.phase.isRecording
                    ? "Live speech and recognized speakers will appear here in real time."
                    : "Listen to Zoom, Google Meet, Teams, or Slack directly via macOS System Audio, or run the interactive 3-speaker Live Demo Call."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            }

            if !controller.phase.isBusy {
                HStack(spacing: 12) {
                    Button {
                        controller.startLiveConferenceCall()
                    } label: {
                        Label("Start Listening", systemImage: "record.circle.fill")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        controller.startLiveDemoCall()
                    } label: {
                        Label("Run Live Demo Call", systemImage: "play.circle.fill")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                .padding(.top, 4)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - Transcript Row

private struct TranscriptRowView: View {
    let segment: TranscriptSegment
    let speaker: SpeakerProfile?
    let allSpeakers: [SpeakerProfile]
    /// Set on the newest bubble while recording: live words from the same speaker are shown inline.
    var liveTail: LiveCaptions? = nil
    let onRenameSpeaker: (SpeakerProfile) -> Void
    let onReassignSpeaker: (UUID) -> Void

    @State private var isHovering = false

    private var speakerColor: Color {
        speaker?.color ?? .accentColor
    }

    private var speakerLabel: String {
        speaker?.label ?? "Speaker"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Avatar
            ZStack {
                Circle()
                    .fill(speakerColor.opacity(0.18))
                    .frame(width: 34, height: 34)
                Text(speaker?.initials ?? "SP")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(speakerColor)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Menu {
                        if let speaker {
                            Button {
                                onRenameSpeaker(speaker)
                            } label: {
                                Label("Rename '\(speaker.label)'…", systemImage: "pencil")
                            }
                            Divider()
                        }
                        Menu("Reassign this line to…") {
                            ForEach(allSpeakers) { sp in
                                Button {
                                    onReassignSpeaker(sp.id)
                                } label: {
                                    Text(sp.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(speakerLabel)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(speakerColor)
                            if isHovering {
                                Image(systemName: "chevron.down")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    Text(segment.formattedTime)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)

                    if segment.source == .localMicrophone {
                        Text("MIC")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.indigo.opacity(0.15))
                            .foregroundStyle(.indigo)
                            .clipShape(Capsule())
                    }

                    Spacer()
                }

                if let liveTail {
                    LiveTailText(
                        committed: segment.text,
                        captions: liveTail,
                        speakerId: segment.speakerId,
                        source: segment.source,
                        color: speakerColor
                    )
                } else {
                    Text(segment.text)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(3)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isHovering ? Color(nsColor: .controlBackgroundColor).opacity(0.9) : Color(nsColor: .controlBackgroundColor).opacity(0.45))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(speakerColor.opacity(isHovering ? 0.3 : 0.12), lineWidth: 1)
        )
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

/// Committed text of the newest bubble plus, while the same person keeps talking, their live words.
private struct LiveTailText: View {
    let committed: String
    @ObservedObject var captions: LiveCaptions
    let speakerId: UUID
    let source: AudioChannelSource
    let color: Color

    var body: some View {
        let live = captions.items.first { $0.speakerId == speakerId && $0.source == source }?.text
        Group {
            if let live, !live.isEmpty {
                Text(committed) + Text(" " + live).foregroundStyle(.secondary) + Text(" ▍").foregroundStyle(color)
            } else {
                Text(committed)
            }
        }
        .font(.body)
        .foregroundStyle(.primary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .lineSpacing(3)
    }
}

// MARK: - Live Volatile Caption Row

private struct VolatileCaptionRow: View {
    let caption: VolatileCaption

    var body: some View {
        let color = Color(hex: caption.colorHex)
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(color.opacity(0.24))
                    .frame(width: 34, height: 34)
                Image(systemName: "waveform")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(color)
            }
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(caption.speakerLabel)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(color)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.red)
                            .frame(width: 6, height: 6)
                        Text("LIVE")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.16))
                    .foregroundStyle(.red)
                    .clipShape(Capsule())

                    if caption.source == .localMicrophone {
                        Text("MIC")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.indigo.opacity(0.15))
                            .foregroundStyle(.indigo)
                            .clipShape(Capsule())
                    }
                }

                (Text(caption.text)
                    .foregroundStyle(.primary)
                 + Text(" ▍")
                    .foregroundStyle(color))
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(3)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(color.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(color.opacity(0.55), lineWidth: 1.2)
        )
    }
}

// MARK: - Live Listening Status & Audio Level Footer

private struct LiveCaptionsSection: View {
    @ObservedObject var captions: LiveCaptions
    let showPlaceholder: Bool
    /// Speaker/source of the newest bubble; their live words render inside it instead of a new bubble.
    let continuesBubbleOf: (speakerId: UUID, source: AudioChannelSource)?
    let onChange: () -> Void

    var body: some View {
        Group {
            if captions.items.isEmpty && showPlaceholder {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.badge.mic")
                        .foregroundStyle(.secondary)
                    Text("Listening for speech… words will appear here as people talk.")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 20)
            }
            ForEach(captions.items.filter { c in
                !(c.speakerId == continuesBubbleOf?.speakerId && c.source == continuesBubbleOf?.source)
            }) { caption in
                VolatileCaptionRow(caption: caption)
                    .id("volatile-\(caption.id)")
            }
        }
        .onChange(of: captions.items) { _, _ in onChange() }
    }
}

private struct LiveListeningFooterBar: View {
    @ObservedObject var meters: LiveMeters
    @ObservedObject var captions: LiveCaptions
    let isRemoteActive: Bool
    let isMicActive: Bool
    let segmentCount: Int
    let speakerCount: Int

    private var isTranscribing: Bool { !captions.items.isEmpty }
    private var remoteLevel: Float { meters.remoteLevel }
    private var micLevel: Float { meters.micLevel }

    private var hearingAudio: Bool {
        max(remoteLevel, micLevel) > 0.14
    }

    private var statusText: String {
        if isTranscribing {
            return "Transcribing live…"
        } else if hearingAudio {
            return "Hearing speech…"
        } else {
            return "Listening — waiting for speech…"
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 7) {
                Circle()
                    .fill(isTranscribing ? Color.green : (hearingAudio ? Color.orange : Color.red))
                    .frame(width: 9, height: 9)
                Text(statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Divider()
                .frame(height: 16)

            if isRemoteActive {
                ChannelLevelMeter(label: "Call Audio", level: remoteLevel, tint: .blue)
            }

            if isMicActive {
                ChannelLevelMeter(label: "Mic", level: micLevel, tint: .indigo)
            }

            Spacer()

            Text("\(segmentCount) turns • \(speakerCount) \(speakerCount == 1 ? "speaker" : "speakers")")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct ChannelLevelMeter: View {
    let label: String
    let level: Float
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)

            HStack(spacing: 2) {
                ForEach(0..<10, id: \.self) { idx in
                    let threshold = Float(idx + 1) / 10.0
                    let active = level >= threshold * 0.85
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(active ? (idx >= 8 ? Color.orange : tint) : Color.secondary.opacity(0.2))
                        .frame(width: 4, height: active ? 11 : 7)
                }
            }
        }
    }
}

// MARK: - Filter Chip & Rename Sheet

private struct FilterChip: View {
    let title: String
    let color: Color
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(isSelected ? color.opacity(0.2) : Color(nsColor: .controlBackgroundColor))
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? color : Color.secondary.opacity(0.25), lineWidth: 1)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct RenameSpeakerSheet: View {
    let speaker: SpeakerProfile
    @Binding var draftName: String
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle()
                    .fill(speaker.color)
                    .frame(width: 14, height: 14)
                Text("Rename Speaker")
                    .font(.headline)
            }

            Text("Updating this speaker's name will retroactively update every transcript line and matching action item in this meeting.")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("Speaker name (e.g. Sarah Chen)", text: $draftName, onCommit: onSave)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draftName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}
