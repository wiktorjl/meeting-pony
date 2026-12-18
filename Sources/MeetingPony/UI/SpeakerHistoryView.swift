import SwiftUI

struct SpeakerDirectory: View {
    let profiles: [RememberedSpeaker]
    let history: SpeakerHistory
    @Binding var search: String
    @Binding var selection: UUID?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        SidebarSearchField(text: $search, prompt: "SEARCH VOICES…")
            .padding(.horizontal, 10)
            .padding(.bottom, 7)

        Rectangle()
            .fill(AppTheme.hairlineSoft(colorScheme))
            .frame(height: 1)

        if profiles.isEmpty {
            VStack(spacing: 6) {
                Text(search.isEmpty ? "NO VOICES SAVED" : "NO MATCH")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(1.0)
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                Text(search.isEmpty ? "Remember a voice from any transcript." : "Try another name.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            List(selection: $selection) {
                Section {
                    ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                        let count = history.recordings(for: profile.id).count
                        let isSelected = selection == profile.id
                        HStack(spacing: 10) {
                            SpeakerMonogram(profile: profile, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(String(format: "VP-%02d", index + 1))
                                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                                        .foregroundStyle(isSelected ? AppTheme.signalOrange : AppTheme.inkTertiary(colorScheme))
                                    Spacer()
                                    Text("MEM")
                                        .font(AppTheme.monoLabel(8, weight: .bold))
                                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                                }
                                Text(profile.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AppTheme.ink(colorScheme))
                                    .lineLimit(1)
                                Text(String(format: "%02d %@", count, count == 1 ? "TAPE" : "TAPES"))
                                    .font(AppTheme.monoLabel(9, weight: .medium))
                                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                            }
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? AppTheme.selectedRowFill(colorScheme) : Color.clear)
                        .overlay(alignment: .leading) {
                            if isSelected {
                                Rectangle().fill(AppTheme.signalOrange).frame(width: 3)
                            }
                        }
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(AppTheme.hairlineSoft(colorScheme)).frame(height: 1)
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .tag(profile.id)
                    }
                } header: {
                    Text("SAVED VOICEPRINTS")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(1.0)
                        .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                        .padding(.leading, 10)
                        .padding(.top, 6)
                        .padding(.bottom, 2)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(AppTheme.chassisAlt(colorScheme))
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
            .font(AppTheme.monoLabel(size * 0.36, weight: .bold))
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let profile {
            let recordings = history.recordings(for: profile.id, matching: search)
            VStack(alignment: .leading, spacing: 14) {
                // Recessed OLED Voiceprint Header
                HStack(spacing: 14) {
                    SpeakerMonogram(profile: profile, size: 46)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("VOICEPRINT PROFILE // LOCAL")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .tracking(0.9)
                            .foregroundStyle(AppTheme.oledDim)
                        Text(profile.name)
                            .font(.system(size: 22, weight: .semibold))
                            .tracking(-0.3)
                            .foregroundStyle(AppTheme.oledInk)
                            .lineLimit(2)
                            .accessibilityAddTraits(.isHeader)
                        Text(summary(for: recordings).uppercased())
                            .font(AppTheme.monoLabel(9.5, weight: .medium))
                            .foregroundStyle(AppTheme.oledDim)
                    }
                    Spacer()
                    SpeakerProfileMenu(controller: controller, profile: profile)
                }
                .padding(16)
                .background(AppTheme.oledBg(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(AppTheme.oledBorder(colorScheme), lineWidth: 1)
                )

                SidebarSearchField(text: $search, prompt: "FILTER THIS VOICE’S WORDS OR TAPE TITLES…")

                if recordings.isEmpty {
                    VStack(spacing: 7) {
                        Text(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "NO TRANSCRIPT LINES" : "NO MATCHING LINES")
                            .font(AppTheme.monoLabel(10, weight: .bold))
                            .tracking(0.9)
                            .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                        Text(search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? "New matches will appear here. You can also link a speaker from an older transcript."
                             : "Try clearing the filter above.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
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
                        .padding(.bottom, 20)
                    }
                    .id(profile.id)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .frame(maxWidth: 800, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            .background(AppTheme.chassis(colorScheme))
        } else if let error = controller.recognition.loadError {
            ContentUnavailableView("Can’t Load Speakers", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.chassis(colorScheme))
        } else if controller.recognition.profiles.isEmpty {
            VStack(spacing: 9) {
                Text("VOICE BANK EMPTY")
                    .font(AppTheme.monoLabel(11, weight: .bold))
                    .tracking(1.1)
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                Text("Click a speaker pad in any recording and choose “Save & Remember” to track their voice across tapes.")
                    .font(.callout)
                    .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.chassis(colorScheme))
        } else {
            ContentUnavailableView("No matching speakers", systemImage: "magnifyingglass",
                                   description: Text("Try another name or clear the search in the sidebar."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.chassis(colorScheme))
        }
    }

    private func summary(for recordings: [SpeakerHistory.Recording]) -> String {
        let count = recordings.count
        let turns = recordings.reduce(0) { $0 + $1.turns.count }
        let meetings = count == 1 ? "1 tape" : "\(count) tapes"
        return meetings + " · " + (turns == 1 ? "1 turn" : "\(turns) turns")
    }

    private func recordingHeader(_ recording: SpeakerHistory.Recording, profileID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(AppTheme.hairline(colorScheme)).frame(height: 1)
            HStack(spacing: 8) {
                if recording.id == controller.activeMeetingID {
                    if controller.phase.isPaused {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5.5)
                    } else {
                        HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5.5, pulsing: true)
                    }
                }
                Text(recording.title)
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(AppTheme.ink(colorScheme))
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Text(recording.date.formatted(date: .abbreviated, time: .shortened).uppercased())
                    .font(AppTheme.monoLabel(9, weight: .semibold))
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
                    .fixedSize()
            }
            .padding(.top, 8)
            ForEach(recording.nameOnlySpeakers) { speaker in
                if recording.turns.contains(where: { $0.speakerId == speaker.id }) {
                    HStack(spacing: 10) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                        Text("NAME ONLY · \(speaker.label.uppercased())")
                            .font(AppTheme.monoLabel(9.5, weight: .bold))
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            .lineLimit(1)
                            .help("This older recording has the same speaker name, but no saved voice match.")
                        Spacer(minLength: 0)
                        Button("LINK") {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: profileID)
                        }
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.signalOrange)
                        .buttonStyle(.plain)
                        .help("Link this speaker’s lines without training the voiceprint")

                        Button("EXCLUDE") {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: nil)
                        }
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                        .buttonStyle(.plain)
                        .help("Remove this speaker’s lines from this history and keep the transcript intact")
                    }
                    .padding(9)
                    .background(AppTheme.well(colorScheme), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(AppTheme.hairline(colorScheme), lineWidth: 1))
                }
            }
        }
        .padding(.bottom, 6)
        .padding(.top, 10)
    }
}

private struct SpeakerHistoryTurn: View {
    let controller: MeetingController
    let meetingID: UUID
    let turn: TranscriptSegment
    let query: String
    @Binding var editingSegmentID: UUID?
    let open: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button(action: open) {
                Text("@\(turn.formattedTime)")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .foregroundStyle(AppTheme.signalOrange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3.5)
                    .background(AppTheme.selectedChipFill(colorScheme), in: RoundedRectangle(cornerRadius: 3))
                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(AppTheme.signalOrange.opacity(0.45), lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .help("Show this line in the full transcript")
            .accessibilityLabel("Open transcript at \(turn.formattedTime)")

            VStack(alignment: .leading, spacing: 3) {
                EditableTranscriptText(controller: controller, meetingID: meetingID, segment: turn,
                                       query: query, editingSegmentID: $editingSegmentID,
                                       englishOnly: controller.englishOnlyTranscript)
                    .foregroundStyle(AppTheme.ink(colorScheme).opacity(0.9))
                if !controller.englishOnlyTranscript,
                   let translated = turn.translatedText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !translated.isEmpty,
                   translated != turn.text {
                    HStack(alignment: .top, spacing: 5) {
                        Text("TRNS ▸")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.signalOrange)
                            .padding(.top, 2)
                        HighlightedTranscriptText(source: translated, query: query)
                            .font(.system(size: 13))
                            .foregroundStyle(AppTheme.inkSecondary(colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Button(action: open) {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(AppTheme.inkTertiary(colorScheme))
            }
            .buttonStyle(.plain)
            .help("Open in transcript")
            .accessibilityLabel("Open in transcript")
        }
        .padding(.vertical, 9)
        .padding(.trailing, 4)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.hairlineSoft(colorScheme)).frame(height: 1)
        }
    }
}
