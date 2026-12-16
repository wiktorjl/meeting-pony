import SwiftUI

struct SpeakerDirectory: View {
    let profiles: [RememberedSpeaker]
    let history: SpeakerHistory
    @Binding var search: String
    @Binding var selection: UUID?

    var body: some View {
        SidebarSearchField(text: $search, prompt: "Search speakers")
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        if profiles.isEmpty {
            Text(search.isEmpty ? "No saved speakers" : "No matching speakers")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(profiles, selection: $selection) { profile in
                let count = history.recordings(for: profile.id).count
                HStack(spacing: 10) {
                    SpeakerMonogram(profile: profile, size: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name).font(.callout.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                        Text(count == 1 ? "1 meeting" : "\(count) meetings")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 5)
                .tag(profile.id)
            }
            .listStyle(.sidebar)
        }
    }
}

private struct SpeakerMonogram: View {
    let profile: RememberedSpeaker
    let size: CGFloat

    var body: some View {
        let palette = SpeakerProfile.palette
        let color = Color(hex: palette[Int(profile.id.uuid.0) % palette.count])
        Text(SpeakerProfile.initials(for: profile.name))
            .font(.system(size: size * 0.37, weight: .semibold, design: .rounded))
            .frame(width: size, height: size)
            .background(color.opacity(0.17), in: Circle())
            .overlay(Circle().strokeBorder(color.opacity(0.28)))
            .accessibilityHidden(true)
    }
}

struct SpeakerHistoryView: View {
    @ObservedObject var controller: MeetingController
    let profile: RememberedSpeaker?
    let history: SpeakerHistory
    @Binding var search: String
    let openTurn: (UUID, UUID) -> Void
    @State private var editingSegmentID: UUID?

    var body: some View {
        if let profile {
            let recordings = history.recordings(for: profile.id, matching: search)
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    SpeakerMonogram(profile: profile, size: 52)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(profile.name)
                            .font(.system(size: 28, weight: .medium, design: .serif))
                            .lineLimit(2)
                            .accessibilityAddTraits(.isHeader)
                        Text(summary(for: recordings))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    SpeakerProfileMenu(controller: controller, profile: profile)
                }
                SidebarSearchField(text: $search, prompt: "Search this speaker’s words or meeting titles")
                if recordings.isEmpty {
                    if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView("No transcript lines yet", systemImage: "text.bubble",
                            description: Text("New matches will appear here. You can also link a speaker from an older transcript."))
                    } else {
                        ContentUnavailableView.search(text: search)
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(recordings) { recording in
                                Section {
                                    ForEach(recording.turns) { turn in
                                        SpeakerHistoryTurn(controller: controller, meetingID: recording.id,
                                                           turn: turn, query: search, editingSegmentID: $editingSegmentID) {
                                            openTurn(recording.id, turn.id)
                                        }
                                    }
                                } header: {
                                    recordingHeader(recording, profileID: profile.id)
                                }
                            }
                        }
                        .padding(.bottom, 20)
                    }
                    .id(profile.id)
                }
            }
            .padding(.horizontal, 26)
            .padding(.top, 22)
            .frame(maxWidth: 820, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
        } else if let error = controller.recognition.loadError {
            ContentUnavailableView("Can’t Load Speakers", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
        } else if controller.recognition.profiles.isEmpty {
            ContentUnavailableView("No saved speakers", systemImage: "person.crop.circle.badge.plus",
                description: Text("Click a speaker’s name in your latest recording and choose “Save & Remember” to see their words across meetings."))
        } else {
            ContentUnavailableView("No matching speakers", systemImage: "magnifyingglass",
                                   description: Text("Try another name or clear the search in the sidebar."))
        }
    }

    private func summary(for recordings: [SpeakerHistory.Recording]) -> String {
        let count = recordings.count
        let turns = recordings.reduce(0) { $0 + $1.turns.count }
        let meetings = count == 1 ? "1 meeting" : "\(count) meetings"
        return meetings + " · " + (turns == 1 ? "1 turn" : "\(turns) turns")
    }

    private func recordingHeader(_ recording: SpeakerHistory.Recording, profileID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 8) {
                if recording.id == controller.activeMeetingID {
                    if controller.phase.isPaused {
                        Image(systemName: "pause.fill").foregroundStyle(.orange).accessibilityLabel("Paused")
                    } else {
                        PulsingRecordingDot(size: 6)
                    }
                }
                Text(recording.title)
                    .font(.headline)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.top, 7)
            ForEach(recording.nameOnlySpeakers) { speaker in
                if recording.turns.contains(where: { $0.speakerId == speaker.id }) {
                    HStack(spacing: 12) {
                        Label("Name only · \(speaker.label)", systemImage: "questionmark.circle")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help("This older recording has the same speaker name, but no saved voice match.")
                        Spacer(minLength: 0)
                        Button("Link Speaker") {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: profileID)
                        }
                        .help("Link this speaker’s lines without training the voiceprint")
                        Button("Exclude") {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: nil)
                        }
                        .help("Remove this speaker’s lines from this history and keep the transcript intact")
                    }
                    .font(.callout)
                    .buttonStyle(.link)
                    .padding(9)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding(.bottom, 6)
        .padding(.top, 12)
    }
}

private struct SpeakerHistoryTurn: View {
    let controller: MeetingController
    let meetingID: UUID
    let turn: TranscriptSegment
    let query: String
    @Binding var editingSegmentID: UUID?
    let open: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Button(action: open) {
                Text(turn.formattedTime)
                    .font(.system(.callout, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(AppTheme.brandAccent.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppTheme.brandAccent)
            .help("Show this line in the full transcript")
            .accessibilityLabel("Open transcript at \(turn.formattedTime)")

            VStack(alignment: .leading, spacing: 3) {
                EditableTranscriptText(controller: controller, meetingID: meetingID, segment: turn,
                                       query: query, editingSegmentID: $editingSegmentID,
                                       englishOnly: controller.englishOnlyTranscript)
                if !controller.englishOnlyTranscript,
                   let translated = turn.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty,
                   translated != turn.text {
                    HighlightedTranscriptText(source: translated, query: query)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button(action: open) {
                Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Open in transcript")
            .accessibilityLabel("Open in transcript")
        }
        .padding(.vertical, 9)
        .padding(.trailing, 6)
    }
}
