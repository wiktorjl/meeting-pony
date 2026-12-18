import CoreAudio
import Foundation
import Testing
@testable import MeetingPony

struct ZoomAudioTests {
    @Test func automaticAndManualZoomUseTheSameScopedProcesses() {
        let manual = AudioCaptureSource.app(bundleID: "us.zoom.xos", name: "Zoom", subtitle: "")
        #expect(manual == .zoom)
        #expect(AudioCaptureSource.saved(id: manual.id, name: manual.name) == manual)
        #expect(manual.tapBundleIDs.contains("us.zoom.ZoomMeeting"))
        #expect(manual.tapBundleIDs.contains("us.zoom.zCCIMeetingHost"))
        #expect(!manual.tapBundleIDs.contains("us.zoom.ZoomClips"))
        let other = AudioCaptureSource.app(bundleID: "com.example.other", name: "Zoom", subtitle: "")
        #expect(other.tapBundleIDs == ["com.example.other"])
        #expect(ZoomAudioActivity.matchingBundleID(reported: nil, runningApp: "us.zoom.ZoomMeeting") == "us.zoom.ZoomMeeting")
        #expect(ZoomAudioActivity.matchingBundleID(reported: "com.example.other", runningApp: "us.zoom.xos") == nil)
        #expect(ZoomAudioActivity.matchingBundleID(reported: nil, runningApp: "us.zoom.ZoomClips") == nil)
        #expect(ZoomAudioActivity.matchingBundleID(reported: "us.zoom.xos.extra", runningApp: nil) == nil)
    }

    @Test func appCaptureIncludesTheHelpersThatPlayItsCalls() {
        let chrome = AudioCaptureSource.app(bundleID: "com.google.Chrome", name: "Chrome", subtitle: "")
        let installed = ["/Applications/Google Chrome.app"]
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/"
            + "Versions/158.0/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        // Chrome runs from a temporary copy while an update is pending.
        #expect(chrome.ownsProcess(reportedBundleID: "com.google.Chrome",
                                   executablePath: "/private/var/folders/x/Google Chrome.app.bundle/Contents/MacOS/Google Chrome",
                                   appBundlePaths: installed))
        #expect(chrome.ownsProcess(reportedBundleID: "com.google.Chrome.helper", executablePath: nil, appBundlePaths: []))
        #expect(chrome.ownsProcess(reportedBundleID: "com.google.Chrome.helper.renderer", executablePath: nil, appBundlePaths: []))
        #expect(chrome.ownsProcess(reportedBundleID: "", executablePath: helper, appBundlePaths: installed))
        #expect(!chrome.ownsProcess(reportedBundleID: "com.google.Chrome.canary",
                                    executablePath: "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
                                    appBundlePaths: installed))
        #expect(!chrome.ownsProcess(reportedBundleID: "com.example.player",
                                    executablePath: "/Applications/Google Chrome.app.copy/Contents/MacOS/player",
                                    appBundlePaths: installed))
        #expect(!chrome.ownsProcess(reportedBundleID: "com.apple.WebKit.GPU", executablePath: nil, appBundlePaths: installed))

        let zoomApp = ["/Users/me/Applications/zoom.us.app"]
        #expect(AudioCaptureSource.zoom.ownsProcess(
            reportedBundleID: "", executablePath: "/Users/me/Applications/zoom.us.app/Contents/Frameworks/aomhost.app/Contents/MacOS/aomhost",
            appBundlePaths: zoomApp))
        #expect(AudioCaptureSource.zoom.ownsProcess(reportedBundleID: "us.zoom.ZoomMeeting", executablePath: nil, appBundlePaths: []))
        #expect(!AudioCaptureSource.zoom.ownsProcess(reportedBundleID: "us.zoom.ZoomMeeting.extra", executablePath: nil, appBundlePaths: zoomApp))

        let safari = AudioCaptureSource.app(bundleID: "com.apple.Safari", name: "Safari", subtitle: "")
        #expect(safari.ownsProcess(reportedBundleID: "com.apple.WebKit.GPU", executablePath: nil, appBundlePaths: []))
        let faceTime = AudioCaptureSource.app(bundleID: "com.apple.FaceTime", name: "FaceTime", subtitle: "")
        #expect(faceTime.ownsProcess(reportedBundleID: "com.apple.avconferenced", executablePath: nil, appBundlePaths: []))
        #expect(!AudioCaptureSource.allSystemAudio.ownsProcess(reportedBundleID: "com.google.Chrome", executablePath: nil, appBundlePaths: []))
    }

    @Test func mutedCallCanMoveToANewMeetingHelper() {
        var activity = ZoomAudioActivity()
        activity.observe(bundleID: "us.zoom.zCCIMeetingHost", input: false, output: true)
        var detector = ZoomCallDetector()
        #expect(detector.update(activity, at: 0) == nil)
        #expect(detector.update(activity, at: 1) == .began)
        var replacement = ZoomAudioActivity()
        replacement.observe(bundleID: "us.zoom.ZoomHybridConf", input: false, output: true)
        #expect(detector.update(replacement, at: 2) == nil)
        #expect(detector.update(replacement, at: 9) == nil)
    }

    @Test func aggregateIncludesOnlyTheTapAndNoHeadsetInputs() throws {
        let configuration = CoreAudioProcessTap.aggregateDescription(tapUID: "test-tap")
        #expect(configuration[kAudioAggregateDeviceSubDeviceListKey as String] == nil)
        #expect(configuration[kAudioAggregateDeviceMainSubDeviceKey as String] == nil)
        let taps = try #require(configuration[kAudioAggregateDeviceTapListKey as String] as? [[String: Any]])
        #expect(taps.count == 1)
        #expect(taps.first?[kAudioSubTapUIDKey as String] as? String == "test-tap")
    }

    /// An aggregate that waits for the first tapped audio makes Core Audio hold up the tapped
    /// apps' own device starts, so a call app couldn't open its microphone to join.
    @Test func aggregateStartsWithoutWaitingForTappedAudio() {
        let configuration = CoreAudioProcessTap.aggregateDescription(tapUID: "test-tap")
        let autoStart = configuration[kAudioAggregateDeviceTapAutoStartKey as String] as? Bool
        #expect(autoStart != true)
    }

    @MainActor @Test func micActivityCannotHideMissingRemoteAudio() async throws {
        let meters = LiveMeters()
        meters.start(wallClock: false)
        defer { meters.stop() }
        meters.micAccumulator.push(0.8)
        meters.elapsedSeconds = 14
        #expect(!meters.waitingForRemoteAudio)
        meters.elapsedSeconds = 15
        try await Task.sleep(for: .milliseconds(120))
        #expect(meters.waitingForRemoteAudio)
        meters.remoteAccumulator.push(0.2)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!meters.waitingForRemoteAudio)
        meters.stop()
        meters.resume()
        #expect(!meters.waitingForRemoteAudio)
        meters.elapsedSeconds = 30
        #expect(meters.waitingForRemoteAudio)
    }
}
