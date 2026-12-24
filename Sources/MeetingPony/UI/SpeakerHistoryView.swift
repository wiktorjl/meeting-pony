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
                .padding(.top, 7)
                .padding(.bottom, 6)

            Group {
                if profiles.isEmpty {
                    VStack(spacing: 6) {
                        HardwareLED(color: AppTheme.ledMint, isOn: !search.isEmpty, size: 5)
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
                        LazyVStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 5) {
                                Text("SAVED VOICES")
                                    .font(AppTheme.monoLabel(8, weight: .bold))
                                    .tracking(1.0)
                                    .foregroundStyle(AppTheme.inkTertiary)
                                Rectangle()
                                    .fill(AppTheme.hairlineSoft)
                                    .frame(height: 1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.top, 5)
                            .padding(.bottom, 3)

                            ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                                let count = history.recordings(for: profile.id).count
                                SpeakerDirectoryRow(
                                    index: index + 1,
                                    profile: profile,
                                    callCount: count,
                                    isSelected: selection == profile.id,
                                    onSelect: { selection = profile.id }
                                )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .recessedWell(cornerRadius: 3, fill: AppTheme.playlistWell)
            .padding(.horizontal, 7)
            .padding(.bottom, 7)

            HStack {
                let countStr = String(format: "%02d", profiles.count)
                Text("\(countStr) \(profiles.count == 1 ? "VOICE" : "VOICES")")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .foregroundStyle(AppTheme.oledGreen.opacity(0.85))
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .recessedWell(cornerRadius: 2.5, fill: AppTheme.oledTop)
                Spacer()
                WinampTelemetryBadge(text: "LOCAL", tint: AppTheme.oledDim, isLit: false)
            }
            .padding(.horizontal, 7)
            .frame(height: 30)
            .background(
                LinearGradient(
                    colors: [AppTheme.subBarTop, AppTheme.subBarBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(alignment: .top) {
                Rectangle().fill(AppTheme.seam).frame(height: 1)
            }
        }
        .background(AppTheme.surfaceRail)
    }
}

private struct SpeakerDirectoryRow: View {
    let index: Int
    let profile: RememberedSpeaker
    let callCount: Int
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Text(String(format: "%02d.", index))
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .foregroundStyle(isSelected ? AppTheme.signalOrange : AppTheme.inkTertiary.opacity(0.8))
                    .fixedSize()

                SpeakerMonogram(profile: profile, size: 22)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(profile.name)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AppTheme.oledInk : AppTheme.inkSecondary)
                        .lineLimit(1)
                    Text("\(callCount) \(callCount == 1 ? "CALL" : "CALLS")")
                        .font(AppTheme.monoLabel(8, weight: .medium))
                        .foregroundStyle(isSelected ? AppTheme.oledGreen.opacity(0.85) : AppTheme.inkTertiary)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
            .padding(.trailing, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(isSelected ? AppTheme.selectedRow : (isHovered ? AppTheme.hoverRow : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .strokeBorder(isSelected ? AppTheme.signalOrange.opacity(0.35) : .clear, lineWidth: 0.75)
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(AppTheme.signalOrange)
                        .frame(width: 2.5)
                        .padding(.vertical, 2)
                }
            }
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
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
            .background(color, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.2), lineWidth: 0.75)
            )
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
        VStack(spacing: 0) {
            // Aligned 34px Sub-Toolbar matching Left Rail and Transcript/Summary/Ask views
            DeckSubBar(height: AppTheme.subBarHeight, horizontalPadding: 14) {
                HardwareLED(
                    color: profile != nil ? AppTheme.ledMint : AppTheme.inkTertiary,
                    isOn: profile != nil,
                    size: 5
                )
                Text(profile.map { "VOICE · \($0.name.uppercased())" } ?? "VOICE BANK")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .lineLimit(1)
                WinampTelemetryBadge(text: "ON-DEVICE VOICEPRINTS", tint: AppTheme.oledDim, isLit: false)
                Spacer(minLength: 4)
                if let profile {
                    SpeakerProfileMenu(controller: controller, profile: profile)
                }
            }

            if let profile {
                let recordings = history.recordings(for: profile.id, matching: search)
                VStack(alignment: .leading, spacing: 12) {
                    // Recessed OLED Profile Header
                    RecessedOLEDWell(cornerRadius: 3.5) {
                        HStack(spacing: 12) {
                            SpeakerMonogram(profile: profile, size: 38)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.name)
                                    .font(.system(size: 17.5, weight: .semibold))
                                    .foregroundStyle(AppTheme.oledInk)
                                    .lineLimit(2)
                                    .accessibilityAddTraits(.isHeader)
                                Text(summary(for: recordings).uppercased())
                                    .font(AppTheme.monoLabel(9, weight: .medium))
                                    .tracking(0.5)
                                    .foregroundStyle(AppTheme.oledGreen.opacity(0.85))
                            }
                            Spacer()
                            WinampTelemetryBadge(
                                text: "\(profile.confirmations) \(profile.confirmations == 1 ? "SAMPLE" : "SAMPLES")",
                                tint: AppTheme.signalOrange
                            )
                        }
                        .padding(13)
                    }

                    SidebarSearchField(text: $search, prompt: "Filter \(profile.name)’s words or call titles…")

                    if recordings.isEmpty {
                        HardwareEmptyWell(
                            title: search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "NO TRANSCRIPT LINES"
                                : "NO MATCHING LINES",
                            message: search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "New matches will appear here. You can also link a speaker from an older transcript."
                                : "Try clearing the filter above."
                        )
                        Spacer()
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
            } else if let error = controller.recognition.loadError {
                VStack {
                    HardwareEmptyWell(
                        title: "CAN’T LOAD SPEAKERS",
                        message: error,
                        ledColor: AppTheme.ledAmber,
                        ledOn: true
                    )
                    .frame(maxWidth: 480)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if controller.recognition.profiles.isEmpty {
                VStack {
                    HardwareEmptyWell(
                        title: "NO SAVED VOICES YET",
                        message: "Click a speaker chip in any call and choose “Save & Remember” to recognize their voice across future meetings.",
                        ledColor: AppTheme.ledMint,
                        ledOn: true
                    )
                    .frame(maxWidth: 480)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack {
                    HardwareEmptyWell(
                        title: "NO MATCHING VOICES",
                        message: "Try another name or clear the search."
                    )
                    .frame(maxWidth: 440)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(AppTheme.surfacePrimary)
    }

    private func summary(for recordings: [SpeakerHistory.Recording]) -> String {
        let count = recordings.count
        let turns = recordings.reduce(0) { $0 + $1.turns.count }
        let meetings = count == 1 ? "1 call" : "\(count) calls"
        return meetings + " · " + (turns == 1 ? "1 turn" : "\(turns) turns") + " · Saved locally"
    }

    private func recordingHeader(_ recording: SpeakerHistory.Recording, profileID: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            EtchedSeam(axis: .horizontal)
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
                Text(recording.date.formatted(date: .abbreviated, time: .shortened).uppercased())
                    .font(AppTheme.monoLabel(8.5, weight: .medium))
                    .foregroundStyle(AppTheme.inkTertiary)
                    .fixedSize()
            }
            .padding(.top, 6)

            ForEach(recording.nameOnlySpeakers) { speaker in
                if recording.turns.contains(where: { $0.speakerId == speaker.id }) {
                    HStack(spacing: 8) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                        Text("Name only · \(speaker.label)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: profileID)
                        } label: {
                            Text("LINK")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))

                        Button {
                            controller.linkSpeaker(meetingID: recording.id, speakerID: speaker.id, to: nil)
                        } label: {
                            Text("EXCLUDE")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .foregroundStyle(AppTheme.inkSecondary)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                        }
                        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                    }
                    .padding(8)
                    .recessedWell(cornerRadius: 3)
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

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            TranscriptJumpChip(time: turn.formattedTime, action: open)
                .help("Show this line in the full transcript")

            VStack(alignment: .leading, spacing: 3) {
                EditableTranscriptText(controller: controller, meetingID: meetingID, segment: turn,
                                       query: query, editingSegmentID: $editingSegmentID,
                                       englishOnly: controller.englishOnlyTranscript)
                    .foregroundStyle(AppTheme.ink.opacity(0.92))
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
                    .foregroundStyle(isHovered ? AppTheme.signalOrange : AppTheme.inkTertiary)
            }
            .buttonStyle(.plain)
            .help("Open in transcript")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(isHovered ? AppTheme.hoverRow : Color.clear)
        )
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.hairlineSoft).frame(height: 1)
        }
        .onHover { isHovered = $0 }
    }
}
