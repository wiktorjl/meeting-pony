import SwiftUI

/// Shared by the speaker pill and the menu on each transcript turn.
struct SpeakerEditor: View {
    @ObservedObject var controller: MeetingController
    let meetingID: UUID
    let speaker: SpeakerProfile

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    // Naming someone in a recording remembers their voice on this Mac by default;
    // turning this off renames them in this recording only.
    @State private var remember = true
    @State private var error: String?

    private var library: SpeakerRecognition { controller.recognition }
    private var match: SpeakerMatch? { library.match(for: speaker.id) }
    private var hasSample: Bool { library.hasSample(for: speaker.id) }
    private var pendingName: String? { library.pendingName(for: speaker.id) }
    private var cleaned: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var sortedProfiles: [RememberedSpeaker] {
        library.profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var otherSavedProfiles: [RememberedSpeaker] {
        sortedProfiles.filter { $0.id != match?.profileID }
    }
    private var canRemember: Bool {
        library.loadError == nil && match?.kind != .confirmed
            && (hasSample || controller.canRememberLater(meetingID: meetingID, speakerID: speaker.id))
    }
    private var willRemember: Bool { remember && canRemember }
    /// "Speaker 2", "Room Speaker 2", and "You (Mic)" describe channel slots, not people.
    static func isPlaceholderName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: #"^(you \(mic\)|(room )?speaker \d+)$"#,
                             options: [.regularExpression, .caseInsensitive]) != nil
    }
    private var isPlaceholderName: Bool { Self.isPlaceholderName(cleaned) }
    private var canSave: Bool {
        guard !cleaned.isEmpty else { return false }
        if willRemember { return !isPlaceholderName && pendingName != cleaned }
        return cleaned != speaker.label || pendingName != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2).fill(speaker.color).frame(width: 10, height: 10)
                Text("SPEAKER CHANNEL")
                    .font(AppTheme.monoLabel(10.5, weight: .bold))
                    .tracking(0.8)
            }

            if let match, let profile = library.profile(match.profileID) {
                matchDetails(match, profile)
            }

            TextField("Speaker name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)

            if let loadError = library.loadError {
                Text(loadError).font(.caption).foregroundStyle(.red)
            } else if canRemember || hasSample {
                if canRemember {
                    Toggle("Remember this voice", isOn: $remember)
                    Text(rememberCaption)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Editing the name changes this recording only.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if match?.kind != .confirmed, !otherSavedProfiles.isEmpty {
                    Menu(match == nil ? "Confirm as a saved speaker…" : "Confirm as another speaker…") {
                        ForEach(otherSavedProfiles) { profile in
                            Button(profile.name) { pickSavedProfile(profile) }
                        }
                    }
                    .controlSize(.small)
                    .help(hasSample
                          ? "Apply the saved name and update its voiceprint with this speaker’s voice."
                          : "Apply the saved name and update its voiceprint once enough clear speech is heard.")
                }
            } else {
                Text(unavailableReason)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if controller.activeMeetingID != meetingID && !sortedProfiles.isEmpty {
                    historyLink
                }
            }

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(willRemember ? "Save & Remember" : "Save Name", action: save)
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.signalOrange)
                    .disabled(!canSave)
            }
            .controlSize(.small)
        }
        .onAppear {
            name = speaker.label
            // Don't suggest "Speaker 2" as a profile name; start typing over it instead.
            if isPlaceholderName { name = "" }
            remember = true
        }
        .onChange(of: speaker.label) { old, updated in
            if name == old { name = updated }
        }
    }

    private var historyLink: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let id = speaker.profileLink?.profileID, let profile = library.profile(id) {
                Text(speaker.profileLink == .nameOnly(id) ? "Name only · \(profile.name)" : "Linked to \(profile.name)")
                    .font(.callout.weight(.medium))
            }
            Menu("Use a saved speaker…") {
                ForEach(sortedProfiles) { profile in
                    Button(profile.name) {
                        controller.assignSavedSpeaker(meetingID: meetingID, speakerID: speaker.id, to: profile.id)
                        dismiss()
                    }
                }
            }
            .controlSize(.small)
            .help("Apply the saved name and link these lines to that speaker’s history without changing the saved voiceprint.")

            Menu("Link to speaker history…") {
                ForEach(sortedProfiles) { profile in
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
            }
            .controlSize(.small)
            Text("Links these lines without changing the transcript or the saved voiceprint.")
                .font(.caption).foregroundStyle(.secondary)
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
        } else if controller.isFixedMicSpeaker(speaker.id) {
            return "Mic = Only You skips voice recognition."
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
            Label("Saved as \(profile.name)", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                Label(match.kind == .automatic ? "Recognized as \(profile.name)" : "Possibly \(profile.name)",
                      systemImage: "waveform")
                    .font(.callout.weight(.semibold))
                Text("Confirm to use this name and improve the saved voiceprint.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Confirm") { confirm(profile.id) }
                    Button(match.kind == .suggested ? "Dismiss" : "Wrong Speaker") {
                        controller.rejectSpeakerMatch(meetingID: meetingID, speakerID: speaker.id)
                        name = Self.isPlaceholderName(match.originalLabel) ? "" : match.originalLabel
                        error = nil
                    }
                }
                .controlSize(.small)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(speaker.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func pickSavedProfile(_ profile: RememberedSpeaker) {
        if hasSample {
            confirm(profile.id)
        } else {
            do {
                try controller.saveSpeaker(meetingID: meetingID, speakerID: speaker.id, name: profile.name, remember: true)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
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
            Text("OPT ▾")
                .font(AppTheme.monoLabel(9.5, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(AppTheme.oledInk)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 3.5))
                .overlay(RoundedRectangle(cornerRadius: 3.5).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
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
