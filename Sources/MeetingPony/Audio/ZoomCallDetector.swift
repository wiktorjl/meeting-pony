import AppKit
import CoreAudio

/// Only inspect process activity. No microphone, audio tap or window access is
/// needed to tell whether the Zoom desktop client has connected to audio.
struct ZoomAudioActivity: Sendable {
    static let client = "us.zoom.xos"
    static let meeting = "us.zoom.ZoomMeeting"
    static let bundleIDs = [client, meeting, "us.zoom.ZoomPhone", "us.zoom.ZoomHybridConf"]

    private(set) var input = false
    private(set) var output = false
    private(set) var meetingOutput = false

    mutating func observe(bundleID: String, input: Bool, output: Bool) {
        guard Self.bundleIDs.contains(bundleID) else { return }
        self.input = self.input || input
        self.output = self.output || output
        if bundleID == Self.meeting && output { meetingOutput = true }
    }

    static func processes() -> [(AudioHardwareProcess, String)] {
        ((try? AudioHardwareSystem.shared.processes) ?? []).compactMap { process in
            guard let id = try? process.bundleID, bundleIDs.contains(id) else { return nil }
            return (process, id)
        }
    }

    static func current() -> Self {
        var result = Self()
        for (process, id) in processes() {
            result.observe(bundleID: id, input: (try? process.isRunningInput) == true,
                           output: (try? process.isRunningOutput) == true)
        }
        // Core Audio may report the parent bundle even for the meeting helper.
        if result.output && !result.input && !result.meetingOutput {
            result.meetingOutput = !NSRunningApplication.runningApplications(withBundleIdentifier: meeting).isEmpty
        }
        return result
    }
}

/// Report an edge once, even if the user stops recording or the app is busy
/// during a call. Give Zoom time to switch audio devices without splitting it.
struct ZoomCallDetector {
    enum Change: Sendable { case began, ended }
    private var inCall = false
    private var changeSince: TimeInterval?

    static func changes() -> AsyncStream<Change> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .utility) {
                var detector = Self()
                while !Task.isCancelled {
                    let activity = ZoomAudioActivity.current()
                    if let change = detector.update(activity, at: ProcessInfo.processInfo.systemUptime) {
                        continuation.yield(change)
                    }
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    mutating func update(_ activity: ZoomAudioActivity, at now: TimeInterval) -> Change? {
        // An ordinary notification has output alone. A muted meeting can keep
        // running its output stream after Zoom has released its own mic.
        let active = activity.output && (activity.input || activity.meetingOutput || inCall)
        guard active != inCall else {
            changeSince = nil
            return nil
        }
        guard let start = changeSince else {
            changeSince = now
            return nil
        }
        guard now - start >= (active ? 1 : 4) else { return nil }
        inCall = active
        changeSince = nil
        return active ? .began : .ended
    }
}
