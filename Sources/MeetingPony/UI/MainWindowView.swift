import AppKit
import SwiftUI

struct MainWindowView: View {
    @ObservedObject var controller: MeetingController

    @State private var showSummary = true
    @State private var renamingMeetingID: UUID?
    @State private var titleDraft = ""

    private var selectedMeeting: MeetingRecord? { controller.selectedMeeting }

    private var selectedIsLive: Bool {
        selectedMeeting != nil && selectedMeeting?.id == controller.activeMeetingID
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $controller.selectedMeetingID) {
                ForEach(controller.meetings) { meeting in
                    MeetingRow(meeting: meeting, isLive: meeting.id == controller.activeMeetingID)
                        .tag(meeting.id)
                        .contextMenu { contextMenu(for: meeting) }
                }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            detail
        }
        .toolbar { toolbar }
        .frame(minWidth: 760, minHeight: 480)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !controller.phase.isBusy { controller.refreshSources() }
        }
        .alert("Rename Recording", isPresented: Binding(
            get: { renamingMeetingID != nil },
            set: { if !$0 { renamingMeetingID = nil } }
        )) {
            TextField("Title", text: $titleDraft)
            Button("Rename") {
                if let id = renamingMeetingID { controller.updateMeetingTitle(meetingID: id, newTitle: titleDraft) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        VStack(spacing: 0) {
            if let error = controller.errorBanner {
                ErrorStrip(message: error) { controller.errorBanner = nil }
            }

            if let meeting = selectedMeeting {
                TranscriptView(controller: controller, meeting: meeting, isLive: selectedIsLive)
                    .inspector(isPresented: Binding(
                        get: { showSummary && !selectedIsLive },
                        set: { showSummary = $0 }
                    )) {
                        SummaryPanelView(controller: controller, job: controller.summaryJob, meeting: meeting)
                            .inspectorColumnWidth(min: 280, ideal: 340, max: 520)
                    }
            } else {
                ContentUnavailableView {
                    Label("No Recordings", systemImage: "waveform")
                } description: {
                    Text("Pick what to listen to, then press Record. Speakers are transcribed live as they talk.")
                }
            }
        }
        .navigationTitle(selectedMeeting?.title ?? "Meeting Pony")
        .navigationSubtitle(selectedMeeting.map(subtitle) ?? "")
    }

    private func subtitle(_ meeting: MeetingRecord) -> String {
        var parts = [meeting.createdAt.formatted(date: .abbreviated, time: .shortened)]
        if meeting.durationSeconds > 0 { parts.append(meeting.formattedDuration) }
        if !meeting.speakers.isEmpty {
            parts.append("\(meeting.speakers.count) \(meeting.speakers.count == 1 ? "speaker" : "speakers")")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            switch controller.phase {
            case .recording:
                RecordingClock(meters: controller.meters)
                Button {
                    controller.stopRecording()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .help("Stop recording")
            case .starting, .finalizing:
                ProgressView().controlSize(.small)
            case .idle:
                sourceMenu
                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    Label("Record", systemImage: "record.circle")
                }
                .tint(.red)
                .help("Start transcribing \(controller.selectedSource.name)")
            }

            if selectedMeeting != nil {
                Button {
                    showSummary.toggle()
                } label: {
                    Label("Summary", systemImage: "text.append")
                }
                .disabled(selectedIsLive)
                .help("Show or hide the summary panel")
            }
        }
    }

    private var sourceMenu: some View {
        Menu {
            Picker("Listen To", selection: $controller.selectedSource) {
                ForEach(controller.availableSources) { src in
                    Label(src.name, systemImage: src.iconName).tag(src)
                }
            }
            .pickerStyle(.inline)

            if !controller.selectedSource.isMicrophoneOnly {
                Divider()
                Toggle("Also Transcribe My Microphone", isOn: $controller.captureMicrophone)
                if controller.captureMicrophone {
                    Picker("Microphone Picks Up", selection: $controller.micSpeakerMode) {
                        Text("Only Me (Headset)").tag(MicSpeakerMode.onlyYou)
                        Text("Several People (Room)").tag(MicSpeakerMode.recognizeMultiple)
                    }
                }
            }
        } label: {
            Label(controller.selectedSource.name, systemImage: controller.selectedSource.iconName)
                .labelStyle(.titleAndIcon)
        }
        .help("Choose what to transcribe")
    }

    // MARK: - Sidebar context menu

    @ViewBuilder
    private func contextMenu(for meeting: MeetingRecord) -> some View {
        Button("Rename…") {
            titleDraft = meeting.title
            renamingMeetingID = meeting.id
        }
        Button("Copy as Markdown") { controller.copyMarkdownToClipboard(meeting: meeting) }
        Button("Export Markdown…") { controller.exportMarkdownFile(meeting: meeting) }
        Divider()
        Button("Delete", role: .destructive) { controller.deleteMeeting(id: meeting.id) }
            .disabled(meeting.id == controller.activeMeetingID)
    }
}

// MARK: - Helper Views

private struct MeetingRow: View {
    let meeting: MeetingRecord
    let isLive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if isLive {
                    Circle().fill(.red).frame(width: 7, height: 7)
                }
                Text(meeting.title).lineLimit(1)
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        let date = meeting.createdAt.formatted(date: .abbreviated, time: .shortened)
        return isLive || meeting.durationSeconds == 0 ? date : "\(date) · \(meeting.formattedDuration)"
    }
}

/// Observes only `LiveMeters`, so 20 Hz updates re-render just this view.
private struct RecordingClock: View {
    @ObservedObject var meters: LiveMeters

    var body: some View {
        HStack(spacing: 6) {
            // The dot brightens with the incoming audio level so you can tell audio is arriving.
            Circle()
                .fill(.red)
                .opacity(0.35 + 0.65 * Double(min(1, max(meters.remoteLevel, meters.micLevel) * 2)))
                .frame(width: 8, height: 8)
            Text(Self.format(meters.elapsedSeconds))
                .font(.body.monospacedDigit())
        }
        .padding(.horizontal, 6)
        .help("Recording")
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

private struct ErrorStrip: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.1))
    }
}
