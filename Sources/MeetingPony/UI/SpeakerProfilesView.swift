import SwiftUI

/// Shared by the speaker pill and the menu on each transcript turn.
struct SpeakerEditor: View {
    @ObservedObject var controller: MeetingController
    let meetingID: UUID
    let speaker: SpeakerProfile

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    // Naming someone is the clearest signal that they should be recognized next time.
    @State private var remember = true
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(speaker.color).frame(width: 10, height: 10)
                Text("Speaker Details").font(.headline)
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
                if hasSample, match?.kind != .confirmed, library.profiles.contains(where: { $0.id != match?.profileID }) {
                    Menu(match == nil ? "Confirm as a saved speaker…" : "Confirm as another speaker…") {
                        ForEach(library.profiles.filter { $0.id != match?.profileID }) { profile in
                            Button(profile.name) { confirm(profile.id) }
                        }
                    }
                    .controlSize(.small)
                    .help("Apply the saved name and update its voiceprint with this speaker’s voice.")
                }
            } else {
                Text(unavailableReason)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                    .disabled(!canSave)
            }
            .controlSize(.small)
        }
        .onAppear {
            name = speaker.label
            // Don't suggest "Speaker 2" as a profile name; start typing over it instead.
            if isPlaceholderName { name = "" }
        }
        .onChange(of: speaker.label) { old, updated in
            if name == old { name = updated }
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
                        name = match.originalLabel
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

struct SpeakerProfilesView: View {
    @ObservedObject var controller: MeetingController
    @Environment(\.dismiss) private var dismiss
    @State private var renaming: RememberedSpeaker?
    @State private var name = ""
    @State private var removing: RememberedSpeaker?
    @State private var mergingInto: RememberedSpeaker?
    @State private var error: String?

    private var profiles: [RememberedSpeaker] {
        controller.recognition.profiles.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Speaker Profiles", systemImage: "person.2.wave.2")
                .font(.title2.weight(.semibold))
            Text("Meeting Pony recognizes these voices on this Mac. Changes apply to future matches. Existing transcript names stay as they are.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if profiles.isEmpty {
                ContentUnavailableView("No saved speakers", systemImage: "person.crop.circle.badge.plus",
                    description: Text("Click a speaker’s name in your latest recording and select “Remember this voice.”"))
            } else {
                List(profiles) { profile in
                    HStack(spacing: 12) {
                        Text(SpeakerProfile.initials(for: profile.name))
                            .font(.callout.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(AppTheme.brandAccent.opacity(0.12), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).font(.body.weight(.medium)).lineLimit(1)
                            Text(profile.confirmations == 1 ? "1 confirmed sample" : "\(profile.confirmations) confirmed samples")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Rename…") {
                            name = profile.name
                            renaming = profile
                        }
                        Menu {
                            if profiles.count > 1 {
                                Menu("Merge Into") {
                                    ForEach(profiles.filter { $0.id != profile.id }) { other in
                                        Button(other.name) {
                                            mergingInto = other
                                            removing = profile
                                        }
                                    }
                                }
                            }
                            Button("Forget Voice…", role: .destructive) {
                                mergingInto = nil
                                removing = profile
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuIndicator(.hidden)
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel("Manage \(profile.name)")
                    }
                    .padding(.vertical, 5)
                }
                .listStyle(.bordered)
            }

            if let message = error ?? controller.recognition.loadError {
                Text(message).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Label("Voiceprints stay on this Mac. No audio is saved.", systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480, height: 380)
        .alert("Rename Speaker Profile", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        ), presenting: renaming) { profile in
            TextField("Speaker name", text: $name)
            Button("Rename") { perform { try controller.renameProfile(profile.id, to: name) } }
            Button("Cancel", role: .cancel) {}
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
                Text("Combine both voiceprints under \(target.name) and remove \(profile.name)? This can’t be undone.")
            } else {
                Text("Delete the saved voiceprint for \(profile.name) from this Mac? Existing transcripts will keep the name.")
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
