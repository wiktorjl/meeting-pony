import SwiftUI

struct MainWindowView: View {
    @ObservedObject var controller: MeetingController

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 320)
        } detail: {
            VStack(spacing: 0) {
                recordingControlBar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color(nsColor: .windowBackgroundColor))

                Divider()

                if let error = controller.errorBanner {
                    BannerStrip(message: error, isError: true) {
                        controller.errorBanner = nil
                    }
                } else if let status = controller.statusBanner {
                    BannerStrip(message: status, isError: false) {
                        controller.statusBanner = nil
                    }
                }

                if let meeting = controller.selectedMeeting {
                    HSplitView {
                        TranscriptView(controller: controller, meeting: meeting)
                            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)

                        if controller.showInspector {
                            InspectorPanelView(controller: controller, meeting: meeting)
                                .frame(minWidth: 300, idealWidth: 350, maxWidth: 440, maxHeight: .infinity)
                        }
                    }
                } else {
                    welcomeStage
                }
            }
        }
        .frame(minWidth: 960, minHeight: 620)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            // App Brand Header
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9)
                        .fill(LinearGradient(colors: [.indigo, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 32, height: 32)
                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Meeting Pony")
                        .font(.headline)
                    Text(controller.isAppleIntelligenceAvailable ? "Apple Intelligence Ready" : "On-Device Speech Ready")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            // Quick Actions
            VStack(spacing: 6) {
                Button {
                    controller.startLiveDemoCall()
                } label: {
                    HStack {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(.indigo)
                        Text("Run Live Demo Call")
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text("3 Speakers")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.indigo.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(controller.phase.isBusy)

                HStack(spacing: 6) {
                    Button {
                        controller.importAudioFile()
                    } label: {
                        Label("Import Audio", systemImage: "square.and.arrow.down")
                            .font(.caption)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.phase.isBusy)

                    Button {
                        controller.createBlankMeeting()
                    } label: {
                        Label("New", systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(controller.phase.isBusy)
                }
            }
            .padding(12)

            Divider()

            // Meetings List
            List(selection: $controller.selectedMeetingID) {
                Section("Meetings (\(controller.meetings.count))") {
                    ForEach(controller.meetings) { meeting in
                        MeetingSidebarRow(meeting: meeting)
                            .tag(meeting.id)
                            .contextMenu {
                                Button("Copy Markdown") {
                                    controller.copyMarkdownToClipboard(meeting: meeting)
                                }
                                Button("Export Markdown…") {
                                    controller.exportMarkdownFile(meeting: meeting)
                                }
                                Divider()
                                Button("Delete", role: .destructive) {
                                    controller.deleteMeeting(id: meeting.id)
                                }
                            }
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    // MARK: - Top Recording Control Bar

    private var recordingControlBar: some View {
        HStack(spacing: 12) {
            // Audio Source Picker
            HStack(spacing: 6) {
                Picker("Audio Source", selection: $controller.selectedSource) {
                    ForEach(controller.availableSources) { src in
                        Label(src.name, systemImage: src.iconName)
                            .tag(src)
                    }
                }
                .labelsHidden()
                .frame(width: 230)
                .disabled(controller.phase.isBusy)

                Button {
                    controller.refreshSources()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Refresh running conference call apps (Zoom, Chrome, Teams, Slack…)")
                .disabled(controller.phase.isBusy)
            }

            // Mic Toggle & Speaker Mode (hidden only when Microphone-Only source is explicitly selected)
            if !controller.selectedSource.isMicrophoneOnly {
                HStack(spacing: 4) {
                    Toggle(isOn: $controller.captureMicrophone) {
                        Label("Mic", systemImage: controller.captureMicrophone ? "mic.fill" : "mic.slash")
                            .font(.caption.weight(.medium))
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .disabled(controller.phase.isBusy)
                    .help("Also capture your Mac's microphone")

                    if controller.captureMicrophone {
                        Menu {
                            Picker("Microphone Speakers", selection: $controller.micSpeakerMode) {
                                Text("Recognize Multiple Speakers (Room / External Laptop)")
                                    .tag(MicSpeakerMode.recognizeMultiple)
                                Text("Headset Mode (Mic = Only You)")
                                    .tag(MicSpeakerMode.onlyYou)
                            }
                        } label: {
                            Text(controller.micSpeakerMode == .recognizeMultiple ? "Multi-Speaker" : "Only You")
                                .font(.caption)
                        }
                        .controlSize(.small)
                        .disabled(controller.phase.isBusy)
                        .help("Choose whether microphone audio separates multiple voices (e.g., speakers from another laptop) or attributes all mic speech to You")
                    }
                }
            }

            Spacer()

            // Live Waveform & Timer while recording
            if controller.phase.isRecording {
                HStack(spacing: 10) {
                    RecordingMeterCluster(meters: controller.meters, format: formatElapsed)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.08))
                .clipShape(Capsule())
            } else if controller.phase == .finalizing || controller.phase == .summarizing {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(controller.phase == .summarizing ? "Summarizing…" : "Finalizing…")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }

            // Primary Record / Stop Button
            if controller.phase.isRecording {
                Button {
                    controller.stopAndSummarize()
                } label: {
                    Label("Stop & Summarize", systemImage: "stop.circle.fill")
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.regular)
            } else {
                HStack(spacing: 8) {
                    Menu {
                        Toggle("Play Demo Audio Out Loud", isOn: $controller.playDemoAudioOutLoud)
                        Picker("Demo Speed", selection: $controller.demoSpeed) {
                            Text("1.0x (Real-Time Live)").tag(1.0)
                            Text("2.0x (Fast Live Demo)").tag(2.0)
                        }
                        Divider()
                        Button("Start Live Demo Call") {
                            controller.startLiveDemoCall()
                        }
                    } label: {
                        Label("Demo", systemImage: "play.circle")
                    } primaryAction: {
                        controller.startLiveDemoCall()
                    }
                    .controlSize(.regular)
                    .disabled(controller.phase.isBusy)

                    Button {
                        controller.startLiveConferenceCall()
                    } label: {
                        Label("Listen to Call", systemImage: "record.circle.fill")
                            .font(.callout.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                    .controlSize(.regular)
                    .disabled(controller.phase.isBusy)
                }
            }
        }
    }

    // MARK: - Welcome Stage (when no meetings exist yet)

    private var welcomeStage: some View {
        VStack(spacing: 20) {
            Spacer()

            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [.indigo.opacity(0.2), .purple.opacity(0.15)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 92, height: 92)
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(.indigo)
            }

            VStack(spacing: 8) {
                Text("Welcome to Meeting Pony")
                    .font(.largeTitle.weight(.bold))
                Text("Live macOS conference call transcription with acoustic speaker recognition and on-device Apple Intelligence summaries & action items.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 500)
            }

            HStack(spacing: 16) {
                FeatureBadge(icon: "video.fill", title: "Zoom, Meet & Teams", subtitle: "Native Core Audio tap")
                FeatureBadge(icon: "person.2.wave.2.fill", title: "Speaker Recognition", subtitle: "Acoustic voiceprint diarization")
                FeatureBadge(icon: "sparkles", title: "Auto Summary & Actions", subtitle: "On-device Apple Intelligence")
            }
            .padding(.vertical, 6)

            HStack(spacing: 14) {
                Button {
                    controller.startLiveDemoCall()
                } label: {
                    Label("Run Live 3-Speaker Demo Call", systemImage: "play.circle.fill")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .controlSize(.large)

                Button {
                    controller.startLiveConferenceCall()
                } label: {
                    Label("Listen to Live Call", systemImage: "record.circle")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatElapsed(_ sec: TimeInterval) -> String {
        let total = max(0, Int(sec.rounded()))
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Helper Views

private struct MeetingSidebarRow: View {
    let meeting: MeetingRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(meeting.title)
                .font(.callout.weight(.medium))
                .lineLimit(1)

            HStack(spacing: 6) {
                Text(meeting.createdAt, style: .date)
                Text("•")
                Text(meeting.formattedDuration)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                if !meeting.speakers.isEmpty {
                    Label("\(meeting.speakers.count)", systemImage: "person.2")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let actionCount = meeting.summary?.actionItems.count, actionCount > 0 {
                    Label("\(actionCount) actions", systemImage: "checklist")
                        .font(.caption2)
                        .foregroundStyle(.indigo)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

/// Observes only `LiveMeters`, so 20 Hz meter updates re-render just this cluster.
private struct RecordingMeterCluster: View {
    @ObservedObject var meters: LiveMeters
    let format: (TimeInterval) -> String

    var body: some View {
        HStack(spacing: 10) {
            LiveWaveformView(samples: meters.waveform)
                .frame(width: 96, height: 22)

            if let progress = meters.demoProgress {
                ProgressView(value: progress)
                    .frame(width: 64)
            }

            HStack(spacing: 5) {
                Circle()
                    .fill(.red)
                    .frame(width: 8, height: 8)
                Text(format(meters.elapsedSeconds))
                    .font(.callout.monospacedDigit().weight(.semibold))
            }
        }
    }
}

private struct LiveWaveformView: View {
    let samples: [Float]

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(samples.enumerated()), id: \.offset) { _, val in
                Capsule()
                    .fill(Color.red.opacity(0.85))
                    .frame(width: 2, height: max(3, CGFloat(val) * 20))
            }
        }
    }
}

private struct BannerStrip: View {
    let message: String
    let isError: Bool
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? .red : .indigo)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(isError ? Color.red.opacity(0.1) : Color.indigo.opacity(0.08))
    }
}

private struct FeatureBadge: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.indigo)
            Text(title)
                .font(.caption.weight(.semibold))
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 170)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
