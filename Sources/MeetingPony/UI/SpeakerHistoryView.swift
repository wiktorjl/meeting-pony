import SwiftUI

struct SpeakerDirectory: View {
    let profiles: [RememberedSpeaker]
    let history: SpeakerHistory
    @Binding var search: String
    @Binding var selection: UUID?

    var body: some View {
        VStack(spacing: 0) {
            SidebarSearchField(text: $search, prompt: "Search voices…")
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 6)

            if profiles.isEmpty {
                VStack(spacing: 6) {
                    Text(search.isEmpty ? "NO SAVED VOICES" : "NO MATCHES")
                        .font(AppTheme.monoLabel(9.5, weight: .bold))
                        .tracking(0.9)
                        .foregroundStyle(AppTheme.inkTertiary)
                    Text(search.isEmpty ? "Remember a speaker from any transcript." : "Try another name.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        Text("SAVED VOICES")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .tracking(0.9)
                            .foregroundStyle(AppTheme.inkTertiary)
                            .padding(.horizontal, 10)
                            .padding(.top, 6)
                            .padding(.bottom, 3)

                        ForEach(profiles) { profile in
                            let count = history.recordings(for: profile.id).count
                            let isSelected = selection == profile.id
                            Button {
                                selection = profile.id
                            } label: {
                                HStack(spacing: 9) {
                                    SpeakerMonogram(profile: profile, size: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.name)
                                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                            .foregroundStyle(isSelected ? AppTheme.ink : AppTheme.inkSecondary)
                                            .lineLimit(1)
                                        Text("\(count) \(count == 1 ? "call" : "calls")")
                                            .font(AppTheme.monoLabel(8.5, weight: .medium))
                                            .foregroundStyle(AppTheme.inkTertiary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.leading, 10)
                                .padding(.trailing, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(isSelected ? AppTheme.selectedRow : Color.clear)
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
                        }
                    }
                    .padding(.bottom, 10)
                }
            }

            HStack {
                Text("\(profiles.count) \(profiles.count == 1 ? "voice" : "voices")")
                    .font(AppTheme.monoLabel(9, weight: .medium))
                    .foregroundStyle(AppTheme.inkTertiary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Color(hex: "#15181E"))
            .overlay(alignment: .top) {
                Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
            }
        }
        .background(AppTheme.surfaceRail)
    }
}

private struct SpeakerMonogram: View {
    let profile: RememberedSpeaker
    let size: CGFloat

    var body: some View {
        let palette = SpeakerProfile.palette
        let color = Color(hex: palette[Int(profile.id.uuid.0) % palette.count])
        Text(SpeakerProfile.initials(for: profile.name))
            .font(AppTheme.monoLabel(size * 0.38, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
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
            VStack(alignment: .leading, spacing: 12) {
                // Recessed Profile Header
                RecessedOLEDWell(cornerRadius: 5.5) {
                    HStack(spacing: 12) {
                        SpeakerMonogram(profile: profile, size: 38)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(AppTheme.oledInk)
                                .lineLimit(2)
                                .accessibilityAddTraits(.isHeader)
                            Text(summary(for: recordings))
                                .font(AppTheme.monoLabel(9.5, weight: .medium))
                                .foregroundStyle(AppTheme.oledDim)
                        }
                        Spacer()
                        SpeakerProfileMenu(controller: controller, profile: profile)
                    }
                    .padding(14)
                }

                SidebarSearchField(text: $search, prompt: "Filter \(profile.name)’s words or call titles…")

                if recordings.isEmpty {
                    VStack(spacing: 6) {
                        Text(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "NO TRANSCRIPT LINES" : "NO MATCHING LINES")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(AppTheme.inkTertiary)
                        Text(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? "New matches will appear here. You can also link a speaker from an older transcript."
                             : "Try clearing the filter above.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                        .padding(.bottom, 18)
                    }
                    .id(profile.id)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .frame(maxWidth: 760, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            .background(AppTheme.surfacePrimary)
        } else if let error = controller.recognition.loadError {
            ContentUnavailableView("Can’t Load Speakers", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.surfacePrimary)
        } else if controller.recognition.profiles.isEmpty {
            VStack(spacing: 8) {
                Text("NO SAVED VOICES YET")
                    .font(AppTheme.monoLabel(10, weight: .bold))
                    .tracking(0.9)
                    .foregroundStyle(AppTheme.inkTertiary)
                Text("Click a speaker chip in any call and choose “Save & Remember” to recognize their voice across future meetings.")
                    .font(.callout)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.surfacePrimary)
        } else {
            ContentUnavailableView("No matching voices", systemImage: "magnifyingglass",
                                   description: Text("Try another name or clear the search."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.surfacePrimary)
        }
    }

    private func summary(for recordings: [SpeakerHistory.Recording]) -> String {
        let count = recordings.count
        let turns = recordings.reduce(0) { $0 + $1.turns.count }
        let meetings = count == 1 ? "1 call" : "\(count) calls"
        return meetings + " · " + (turns == 1 ? "1 turn" : "\(turns) turns") + " · Saved locally"
    }

    private func recordingHeader(_ recording: SpeakerHistory.Recording, profileID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(AppTheme.hairline).frame(height: 1)
            HStack(spacing: 7) {
                if recording.id == controller.activeMeetingID {
                    HardwareLED(
                        color: controller.phase.isPaused ? AppTheme.ledAmber : AppTheme.signalOrange,
                        isOn: true,
                        size: 5,
                        pulsing: !controller.phase.isPaused
                    )
                }
                Text(recording.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.ink)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(recording.date.formatted(date: .abbreviated, time: .shortened))
                    .font(AppTheme.monoLabel(9, weight: .medium))
                    .foregroundStyle(AppTheme.inkTertiary)
                    .fixedSize()
            }
            .padding(.top, 7)

            ForEach(recording.nameOnlySpeakers) { speaker in
                if recording.turns.contains(where: { $0.speakerId == speaker.id }) {
                    HStack(spacing: 8) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                        Text("Name only · \(speaker.label)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button("Link") {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: profileID)
                        }
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .buttonStyle(.plain)

                        Button("Exclude") {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: nil)
                        }
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary)
                        .buttonStyle(.plain)
                    }
                    .padding(8)
                    .recessedWell(cornerRadius: 4)
                }
            }
        }
        .padding(.bottom, 5)
        .padding(.top, 8)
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
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(action: open) {
                Text(turn.formattedTime)
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(AppTheme.selectedTint, in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(AppTheme.signalOrange.opacity(0.4), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .help("Show this line in the full transcript")

            VStack(alignment: .leading, spacing: 3) {
                EditableTranscriptText(controller: controller, meetingID: meetingID, segment: turn,
                                       query: query, editingSegmentID: $editingSegmentID,
                                       englishOnly: controller.englishOnlyTranscript)
                    .foregroundStyle(AppTheme.ink.opacity(0.9))
                if !controller.englishOnlyTranscript,
                   let translated = turn.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty,
                   translated != turn.text {
                    HStack(alignment: .top, spacing: 5) {
                        Text("EN")
                            .font(AppTheme.monoLabel(8, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                            .padding(.top, 2)
                        HighlightedTranscriptText(source: translated, query: query)
                            .font(.system(size: 12.5))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Button(action: open) {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary)
            }
            .buttonStyle(.plain)
            .help("Open in transcript")
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
        }
    }
}
