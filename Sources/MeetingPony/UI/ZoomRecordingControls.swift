import SwiftUI

struct ZoomRecordingControls: View {
    @ObservedObject var controller: MeetingController

    var body: some View {
        Toggle("Automatically Record Zoom Calls", isOn: $controller.autoRecordZoom)
            .help("Start a new recording when Zoom desktop call audio begins and stop when it ends.")
        if controller.autoRecordZoom {
            Toggle("Include My Mic in Zoom Recordings", isOn: $controller.includeMicInZoomRecordings)
                .disabled(controller.isAutomaticZoomRecording)
            Text("Including your mic records it even when muted in Zoom.")
                .font(.caption)
        }
    }
}
