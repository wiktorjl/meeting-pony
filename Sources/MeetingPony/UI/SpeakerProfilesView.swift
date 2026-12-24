import SwiftUI

/// Shared by the speaker pill and the menu on each transcript turn.
struct SpeakerEditor: View {
    @ObservedObject var controller: MeetingController
    let meetingID: UUID
    let speaker: SpeakerProfile

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    // A voiceprint is biometric data, usually someone else's, so saving one is an explicit choice.
    @State private var remember = false
    @State private var error: String?

    private var library: SpeakerRecognition { controller.recognition }
    private var match: SpeakerMatch? { library.match(for: speaker.id) }
    private var hasSample: Bool { library.hasSample(for: speaker.id) }
    private var pendingName: String? { library.pendingName(for: speaker.id) }
    private var cleaned: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canRemember: Bool {
        library.loadError == nil && match == nil
            && (hasSample || controller.canRememberLater(meetingID: meetingID, speakerID: speaker.id))
    }
    private var willRemember: Bool { remember && canRemember }
    /// "Speaker 2" describes a slot in one recording, not a person.
    private var isPlaceholderName: Bool {
        cleaned.range(of: #"^speaker \d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    private var canSave: Bool {
        guard !cleaned.isEmpty else { return false }
        if willRemember { return !isPlaceholderName && pendingName != cleaned }
        return cleaned != speaker.label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(speaker.color)
                    .frame(width: 8, height: 8)
                    .shadow(color: speaker.color.opacity(0.6), radius: 2)
                Text("SPEAKER")
                    .font(AppTheme.monoLabel(9.5, weight: .bold))
                    .tracking(0.9)
                    .foregroundStyle(AppTheme.ink)
            }

            if let match, let profile = library.profile(match.profileID) {
                matchDetails(match, profile)
            }

            TextField("Speaker name", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(AppTheme.ink)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .recessedWell(cornerRadius: 3)
                .onSubmit(save)

            if let loadError = library.loadError {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                        Text(loadError)
                            .font(.caption)
                            .foregroundStyle(AppTheme.ledAmber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button {
                        do {
                            try controller.resetCorruptVoiceLibrary()
                            error = nil
                        } catch {
                            self.error = error.localizedDescription
                        }
                    } label: {
                        Text("MOVE ASIDE & START OVER")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .frame(height: 23)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                    Text("Backs up the unreadable voice file aside so you can save and recognize voices again.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(9)
                .recessedWell(cornerRadius: 3, accentBorder: AppTheme.ledAmber.opacity(0.45))
            } else if canRemember || hasSample {
                if canRemember {
                    HardwareToggleRow(title: "Remember this voice", isOn: $remember, accentColor: AppTheme.ledMint)
                    Text(rememberCaption)
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Editing the name changes this recording only.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.inkSecondary)
                }
                if hasSample, match?.kind != .confirmed, library.profiles.contains(where: { $0.id != match?.profileID }) {
                    Menu {
                        ForEach(library.profiles.filter { $0.id != match?.profileID }) { profile in
                            Button(profile.name) { confirm(profile.id) }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(match == nil ? "CONFIRM AS SAVED SPEAKER…" : "CONFIRM AS ANOTHER SPEAKER…")
                                .font(AppTheme.monoLabel(8.5, weight: .bold))
                                .tracking(0.4)
                            Spacer()
                            Image(systemName: "chevron.down")
                                .font(.system(size: 7.5, weight: .bold))
                        }
                        .foregroundStyle(AppTheme.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                    }
                    .menuStyle(.button)
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                    .menuIndicator(.hidden)
                    .help("Apply the saved name and update its voiceprint with this speaker’s voice.")
                }
            } else {
                Text(unavailableReason)
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.activeMeetingID != meetingID && !library.profiles.isEmpty {
                    historyLink
                }
            }

            if let error {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.signalOrange, isOn: true, size: 5)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(AppTheme.signalOrange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 6) {
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Text("CANCEL")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(AppTheme.inkSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                .keyboardShortcut(.cancelAction)

                Button(action: save) {
                    Text(willRemember ? "SAVE & REMEMBER" : "SAVE NAME")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.5)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 25)
                }
                .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))
                .disabled(!canSave)
                .opacity(canSave ? 1 : 0.45)
            }
        }
        .onAppear {
            name = speaker.label
            // Don't suggest "Speaker 2" as a profile name; start typing over it instead.
            if isPlaceholderName { name = "" }
            // Keep a requested enrollment that is still waiting for clear speech.
            remember = pendingName != nil
        }
        .onChange(of: speaker.label) { old, updated in
            if name == old { name = updated }
        }
    }

    private var historyLink: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let id = speaker.profileLink?.profileID, let profile = library.profile(id) {
                HStack(spacing: 5) {
                    HardwareLED(color: AppTheme.ledBlue, isOn: true, size: 4.5)
                    Text(speaker.profileLink == .nameOnly(id) ? "Name only · \(profile.name)" : "Linked to \(profile.name)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(AppTheme.ink)
                }
            }
            Menu {
                ForEach(library.profiles) { profile in
                    Button(profile.name) {
                        controller.linkSpeaker(meetingID: meetingID, speakerID: speaker.id, to: profile.id)
                        dismiss()
                    }
                }
                if speaker.profileLink?.profileID != nil {
                    Divider()
                    Button("Unlink from History") {
                        controller.linkSpeaker(meetingID: meetingID, speakerID: speaker.id, to: nil)
                        dismiss()
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text("LINK TO SPEAKER HISTORY…")
                        .font(AppTheme.monoLabel(8.5, weight: .bold))
                        .tracking(0.4)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                }
                .foregroundStyle(AppTheme.ink)
                .padding(.horizontal, 8)
                .frame(height: 24)
            }
            .menuStyle(.button)
            .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
            .menuIndicator(.hidden)

            Text("Links these lines without changing the transcript or the saved voiceprint.")
                .font(.caption)
                .foregroundStyle(AppTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var rememberCaption: String {
        if let pendingName, pendingName == cleaned {
            return "Waiting for a few seconds of clear speech to save \(pendingName)’s voice."
        }
        if remember && isPlaceholderName {
            return "Enter this person’s name to remember their voice."
        }
        let later = hasSample ? "" : " once Meeting Pony has heard a few seconds of clear speech"
        if !cleaned.isEmpty, let existing = library.profile(named: cleaned) {
            return "Adds this sample to \(existing.name)’s saved voice\(later)."
        }
        return "Saves a voiceprint on this Mac\(later), so this speaker is recognized in future meetings. Only save voices with permission."
    }

    private var unavailableReason: String {
        if library.meetingID != meetingID {
            return "You can rename this speaker. Voice samples are only available until the next recording or app restart."
        } else if !NeuralSpeakerEmbedder.shared.isReady {
            return "The voice recognition model is unavailable. You can still rename this speaker."
        } else if controller.activeMeetingID == meetingID {
            return "Remembering a voice needs a few seconds of clear speech from one speaker."
        }
        return "No clear voice sample is available. You can still rename this speaker."
    }

    @ViewBuilder
    private func matchDetails(_ match: SpeakerMatch, _ profile: RememberedSpeaker) -> some View {
        if match.kind == .confirmed {
            HStack(spacing: 6) {
                HardwareLED(color: AppTheme.ledMint, isOn: true, size: 5)
                Text("SAVED AS \(profile.name.uppercased())")
                    .font(AppTheme.monoLabel(9, weight: .bold))
                    .foregroundStyle(AppTheme.ledMint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .recessedWell(cornerRadius: 3, accentBorder: AppTheme.ledMint.opacity(0.35))
        } else {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    HardwareLED(color: AppTheme.ledAmber, isOn: true, size: 5)
                    Text(match.kind == .automatic ? "RECOGNIZED AS \(profile.name.uppercased())" : "POSSIBLY \(profile.name.uppercased())")
                        .font(AppTheme.monoLabel(9, weight: .bold))
                        .foregroundStyle(AppTheme.ledAmber)
                }
                Text("Confirm to use this name and improve the saved voiceprint.")
                    .font(.caption)
                    .foregroundStyle(AppTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button {
                        confirm(profile.id)
                    } label: {
                        Text("CONFIRM")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .frame(height: 22)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(variant: .orange, cornerRadius: 2.5))

                    Button {
                        controller.rejectSpeakerMatch(meetingID: meetingID, speakerID: speaker.id)
                        name = match.originalLabel
                        error = nil
                    } label: {
                        Text(match.kind == .suggested ? "DISMISS" : "WRONG SPEAKER")
                            .font(AppTheme.monoLabel(8.5, weight: .bold))
                            .foregroundStyle(AppTheme.inkSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                    }
                    .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .recessedWell(cornerRadius: 3, accentBorder: AppTheme.ledAmber.opacity(0.4))
        }
    }

    private func confirm(_ id: UUID) {
        do {
            try controller.confirmSpeaker(meetingID: meetingID, speakerID: speaker.id, profileID: id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() {
        guard canSave else { return }
        do {
            try controller.saveSpeaker(meetingID: meetingID, speakerID: speaker.id, name: cleaned, remember: willRemember)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct SpeakerProfileMenu: View {
    @ObservedObject var controller: MeetingController
    let profile: RememberedSpeaker
    @State private var renaming: RememberedSpeaker?
    @State private var name = ""
    @State private var removing: RememberedSpeaker?
    @State private var mergingInto: RememberedSpeaker?
    @State private var error: String?

    var body: some View {
        Menu {
            Text(profile.confirmations == 1 ? "1 confirmed sample" : "\(profile.confirmations) confirmed samples")
            Label("Voiceprints stay on this Mac", systemImage: "lock")
            Divider()
            Button("Rename Profile…", systemImage: "pencil") {
                name = profile.name
                renaming = profile
            }
            if controller.recognition.profiles.count > 1 {
                Menu("Merge Into", systemImage: "person.2") {
                    ForEach(controller.recognition.profiles.filter { $0.id != profile.id }) { other in
                        Button(other.name) {
                            mergingInto = other
                            removing = profile
                        }
                    }
                }
            }
            Divider()
            Button("Forget Voice…", systemImage: "trash", role: .destructive) {
                mergingInto = nil
                removing = profile
            }
        } label: {
            HStack(spacing: 4) {
                Text("MANAGE")
                    .font(AppTheme.monoLabel(8.5, weight: .bold))
                    .tracking(0.5)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
            }
            .foregroundStyle(AppTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: 22)
        }
        .menuIndicator(.hidden)
        .menuStyle(.button)
        .buttonStyle(HardwareKeyButtonStyle(cornerRadius: 2.5))
        .fixedSize()
        .accessibilityLabel("Manage \(profile.name)")
        .help("Rename, merge, or forget this speaker profile")
        .alert("Couldn’t Update Profile", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
        .alert("Rename Speaker Profile", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        ), presenting: renaming) { profile in
            TextField("Speaker name", text: $name)
            Button("Rename") { perform { try controller.renameProfile(profile.id, to: name) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Earlier recordings keep their original labels and stay in this speaker’s history.")
        }
        .alert(mergingInto == nil ? "Forget Voice?" : "Merge Speaker Profiles?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { profile in
            if let target = mergingInto {
                Button("Merge", role: .destructive) { perform { try controller.mergeProfile(profile.id, into: target.id) } }
            } else {
                Button("Forget Voice", role: .destructive) { perform { try controller.forgetProfile(profile.id) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { profile in
            if let target = mergingInto {
                Text("Combine both voiceprints and meeting histories under \(target.name) and remove \(profile.name)? This can’t be undone.")
            } else {
                Text("Delete the voiceprint for \(profile.name) and unlink their meeting history? The transcripts will keep their names and text.")
            }
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
