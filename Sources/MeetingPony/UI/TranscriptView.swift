import SwiftUI

struct TranscriptView: View {
    @ObservedObject var controller: MeetingController
    let meeting: MeetingRecord
    /// True while this meeting is the one being recorded.
    let isLive: Bool

    @State private var renamingSpeaker: SpeakerProfile?
    @State private var renameDraft = ""
    /// Auto-follow the live edge unless the user scrolls up to review earlier text.
    @State private var followLive = true
    @State private var userIsScrolling = false

    var body: some View {
        Group {
            if meeting.segments.isEmpty && !isLive {
                ContentUnavailableView(
                    "No Speech Transcribed",
                    systemImage: "waveform",
                    description: Text("Nothing was picked up in this recording.")
                )
            } else {
                transcript
            }
        }
        .alert("Rename Speaker", isPresented: Binding(
            get: { renamingSpeaker != nil },
            set: { if !$0 { renamingSpeaker = nil } }
        )) {
            TextField("Name", text: $renameDraft)
            Button("Rename") {
                if let sp = renamingSpeaker {
                    controller.renameSpeaker(meetingID: meeting.id, speakerID: sp.id, newLabel: renameDraft)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Updates every line from this speaker.")
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    // While recording, the current speaker's in-progress words continue their latest line.
                    let liveTail = isLive ? meeting.segments.last : nil
                    ForEach(meeting.segments) { segment in
                        TranscriptRow(
                            segment: segment,
                            speaker: meeting.speaker(for: segment.speakerId),
                            allSpeakers: meeting.speakers,
                            liveTail: segment.id == liveTail?.id ? controller.liveCaptions : nil,
                            onRename: { sp in
                                renameDraft = sp.label
                                renamingSpeaker = sp
                            },
                            onReassign: { newID in
                                controller.reassignSegment(meetingID: meeting.id, segmentID: segment.id, newSpeakerID: newID)
                            }
                        )
                        .id(segment.id)
                    }

                    if isLive {
                        LiveCaptionsSection(
                            captions: controller.liveCaptions,
                            showPlaceholder: meeting.segments.isEmpty,
                            continuesLineOf: meeting.segments.last.map { ($0.speakerId, $0.source) },
                            onChange: { if followLive { proxy.scrollTo(Self.bottomID, anchor: .bottom) } }
                        )
                    }

                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .onScrollPhaseChange { _, phase in
                userIsScrolling = phase == .interacting || phase == .tracking
            }
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y + geo.containerSize.height >= geo.contentSize.height - 60
            } action: { _, nearBottom in
                // Only user-driven scrolling changes follow mode; content growth never does.
                if userIsScrolling { followLive = nearBottom }
            }
            .onChange(of: meeting.segments.count) { _, _ in
                if isLive && followLive { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
            .onChange(of: meeting.segments.last?.text) { _, _ in
                if isLive && followLive { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if isLive && !followLive {
                    Button {
                        followLive = true
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                    } label: {
                        Label("Jump to Live", systemImage: "arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(14)
                }
            }
        }
    }

    private static let bottomID = "transcript-bottom"
}

// MARK: - Rows

private struct SpeakerHeader: View {
    let name: String
    let color: Color
    let time: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(name)
                .font(.callout.weight(.semibold))
                .foregroundStyle(color)
            if let time {
                Text(time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct TranscriptRow: View {
    let segment: TranscriptSegment
    let speaker: SpeakerProfile?
    let allSpeakers: [SpeakerProfile]
    /// Set on the newest line while recording, so the same speaker's live words show inline.
    var liveTail: LiveCaptions? = nil
    let onRename: (SpeakerProfile) -> Void
    let onReassign: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Menu {
                if let speaker {
                    Button("Rename \u{201C}\(speaker.label)\u{201D}…") { onRename(speaker) }
                }
                if allSpeakers.count > 1 {
                    Menu("This Line Was Said By") {
                        ForEach(allSpeakers.filter { $0.id != speaker?.id }) { sp in
                            Button(sp.label) { onReassign(sp.id) }
                        }
                    }
                }
            } label: {
                SpeakerHeader(
                    name: speaker?.label ?? "Speaker",
                    color: speaker?.color ?? .accentColor,
                    time: segment.formattedTime
                )
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Rename or reassign speaker")

            Group {
                if let liveTail {
                    LiveTailText(committed: segment.text, captions: liveTail, speakerId: segment.speakerId, source: segment.source)
                } else {
                    Text(segment.text)
                }
            }
            .font(.body)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The newest line's committed text plus, while the same person keeps talking, their live words in grey.
private struct LiveTailText: View {
    let committed: String
    @ObservedObject var captions: LiveCaptions
    let speakerId: UUID
    let source: AudioChannelSource

    var body: some View {
        let live = captions.items.first { $0.speakerId == speakerId && $0.source == source }?.text ?? ""
        if live.isEmpty {
            Text(committed)
        } else {
            Text(committed) + Text(" " + live).foregroundStyle(.secondary)
        }
    }
}

/// Observes only `LiveCaptions`, so per-word updates re-render just the in-progress lines.
private struct LiveCaptionsSection: View {
    @ObservedObject var captions: LiveCaptions
    let showPlaceholder: Bool
    /// Speaker/channel of the newest line; their live words render inside it instead of on a new line.
    let continuesLineOf: (speakerId: UUID, source: AudioChannelSource)?
    let onChange: () -> Void

    var body: some View {
        Group {
            if captions.items.isEmpty && showPlaceholder {
                Text("Listening…")
                    .foregroundStyle(.secondary)
            }
            ForEach(captions.items.filter { c in
                !(c.speakerId == continuesLineOf?.speakerId && c.source == continuesLineOf?.source)
            }) { caption in
                VStack(alignment: .leading, spacing: 3) {
                    SpeakerHeader(name: caption.speakerLabel, color: Color(hex: caption.colorHex), time: nil)
                    Text(caption.text)
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .id("live-\(caption.id)")
            }
        }
        .onChange(of: captions.items) { _, _ in onChange() }
    }
}
