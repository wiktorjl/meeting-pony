import AppKit
import CoreAudio
import Foundation

struct AudioCaptureSource: Identifiable, Hashable {
    /// Stable across restarts and audio-state changes: "system-all", "mic-room" or "app-<bundle ID>".
    let id: String
    let name: String
    let subtitle: String
    let iconName: String
    let bundleIdentifier: String?
    let isAllSystemAudio: Bool
    let isMicrophoneOnly: Bool
    let isKnownConferencingApp: Bool
    /// False for a chosen app that isn't running. It stays chosen and is tapped by bundle ID.
    var isRunning = true

    // A choice is its `id` alone, so a fresh listing (new process, different audio
    // state) still matches what someone picked instead of looking like a new source.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    static let zoom = app(bundleID: ZoomAudioActivity.client, name: "Zoom", subtitle: "Zoom call audio")

    var isZoom: Bool { bundleIdentifier == ZoomAudioActivity.client }

    var tapBundleIDs: [String] {
        guard let bundleIdentifier else { return [] }
        return isZoom ? ZoomAudioActivity.bundleIDs : [bundleIdentifier]
    }

    static let allSystemAudio = AudioCaptureSource(
        id: "system-all",
        name: "All System Audio",
        subtitle: "Zoom, Google Meet, Teams, Browser & System Calls",
        iconName: "speaker.wave.3.fill",
        bundleIdentifier: nil,
        isAllSystemAudio: true,
        isMicrophoneOnly: false,
        isKnownConferencingApp: true
    )

    static let microphoneOnly = AudioCaptureSource(
        id: "mic-room",
        name: "Microphone (Room / External Speakers)",
        subtitle: "Recognizes multiple speakers from another laptop or in-person",
        iconName: "mic.and.signal.meter.fill",
        bundleIdentifier: nil,
        isAllSystemAudio: false,
        isMicrophoneOnly: true,
        isKnownConferencingApp: true
    )

    /// One app's audio. The tap finds the app's processes by bundle ID when recording starts.
    static func app(bundleID: String, name: String, subtitle: String) -> AudioCaptureSource {
        let known = AudioSourceDiscovery.knownApp(bundleID)
        return AudioCaptureSource(
            id: "app-\(bundleID)", name: known?.label ?? name, subtitle: subtitle,
            iconName: known?.icon ?? "waveform", bundleIdentifier: bundleID,
            isAllSystemAudio: false, isMicrophoneOnly: false, isKnownConferencingApp: known != nil
        )
    }

    /// A choice saved by an earlier launch, before discovery has run.
    static func saved(id: String, name: String?) -> AudioCaptureSource? {
        switch id {
        case allSystemAudio.id: return .allSystemAudio
        case microphoneOnly.id: return .microphoneOnly
        default:
            guard id.hasPrefix("app-"), id.count > 4 else { return nil }
            let bundleID = String(id.dropFirst(4))
            return app(bundleID: bundleID, name: name ?? bundleID, subtitle: "").notRunning
        }
    }

    /// The same choice while its app isn't running.
    var notRunning: AudioCaptureSource {
        guard let bundleIdentifier else { return self }
        var source = Self.app(bundleID: bundleIdentifier, name: name, subtitle: "Not running")
        source.isRunning = false
        return source
    }

    /// System processes that play an app's call audio on its behalf.
    /// FaceTime calls play from avconferenced, and Safari plays web audio from WebKit's GPU
    /// process (which may include other WebKit apps' sound; there is no narrower way).
    static let sharedAudioProcesses: [String: Set<String>] = [
        "com.apple.FaceTime": ["com.apple.avconferenced"],
        "com.apple.Safari": ["com.apple.WebKit.GPU"]
    ]

    /// Whether a process plays this app's audio. Chromium browsers and Electron apps (Meet,
    /// Teams, Slack, Discord) play calls from `<app>.helper` processes, and Zoom can run a
    /// call in one of the helper apps inside its bundle, so the app's own process is often silent.
    /// - Parameters:
    ///   - reportedBundleID: Core Audio's bundle ID for the process, which can be empty.
    ///   - executablePath: The process's executable, if it could be read.
    ///   - appBundlePaths: Where the chosen app is installed or running from.
    func ownsProcess(reportedBundleID: String, executablePath: String?, appBundlePaths: [String]) -> Bool {
        guard let bundleIdentifier else { return false }
        if tapBundleIDs.contains(reportedBundleID)
            || reportedBundleID == bundleIdentifier + ".helper"
            || reportedBundleID.hasPrefix(bundleIdentifier + ".helper.")
            || Self.sharedAudioProcesses[bundleIdentifier]?.contains(reportedBundleID) == true {
            return true
        }
        guard let executablePath else { return false }
        return appBundlePaths.contains { bundle in
            !bundle.isEmpty && executablePath.hasPrefix(bundle.hasSuffix("/") ? bundle : bundle + "/")
        }
    }
}

enum AudioSourceDiscovery {
    private static let conferencingBundles: [String: (label: String, icon: String)] = [
        ZoomAudioActivity.client: ("Zoom", "video.fill"),
        "com.google.Chrome": ("Google Chrome (Meet / Calls)", "globe"),
        "com.apple.Safari": ("Safari (Meet / Calls)", "safari.fill"),
        "company.thebrowser.Browser": ("Arc Browser (Meet / Calls)", "globe"),
        "com.brave.Browser": ("Brave Browser (Meet / Calls)", "globe"),
        "com.microsoft.edgemac": ("Microsoft Edge (Meet / Calls)", "globe"),
        "org.mozilla.firefox": ("Firefox (Meet / Calls)", "globe"),
        "com.microsoft.teams2": ("Microsoft Teams", "person.3.fill"),
        "com.microsoft.teams": ("Microsoft Teams", "person.3.fill"),
        "com.tinyspeck.slackmacgap": ("Slack Huddles", "number.square.fill"),
        "com.apple.FaceTime": ("FaceTime", "video.bubble.fill"),
        "com.cisco.webexmeetingsapp": ("Webex", "video.fill"),
        "com.hnc.Discord": ("Discord", "headphones")
    ]

    static func knownApp(_ bundleID: String) -> (label: String, icon: String)? {
        conferencingBundles[bundleID]
    }

    static func discoverSources() -> [AudioCaptureSource] {
        var result: [AudioCaptureSource] = [.allSystemAudio, .microphoneOnly]

        let myPID = ProcessInfo.processInfo.processIdentifier
        var audioPIDs = Set<pid_t>()
        for objID in fetchCoreAudioProcessObjects() {
            if let pid = fetchPID(for: objID), pid != myPID {
                audioPIDs.insert(pid)
            }
        }

        var seenBundleIDs = Set<String>()
        var conferencingApps: [AudioCaptureSource] = []
        var otherAudioApps: [AudioCaptureSource] = []

        // First collect running apps that either are known conferencing apps or active audio processes
        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier != myPID,
                  let bundleID = app.bundleIdentifier,
                  app.activationPolicy == .regular || conferencingBundles[bundleID] != nil
            else { continue }

            let hasAudio = audioPIDs.contains(app.processIdentifier)
            if conferencingBundles[bundleID] != nil {
                if seenBundleIDs.insert(bundleID).inserted {
                    conferencingApps.append(.app(bundleID: bundleID, name: bundleID,
                                                 subtitle: hasAudio ? "Active audio session" : "Running — tap ready"))
                }
            } else if hasAudio, let localizedName = app.localizedName {
                if seenBundleIDs.insert(bundleID).inserted {
                    otherAudioApps.append(.app(bundleID: bundleID, name: localizedName, subtitle: "Active audio process"))
                }
            }
        }

        conferencingApps.sort { $0.name < $1.name }
        otherAudioApps.sort { $0.name < $1.name }
        result.append(contentsOf: conferencingApps)
        result.append(contentsOf: otherAudioApps)
        return result
    }

    /// The Core Audio process objects playing this source's audio right now: the app and its
    /// helpers (see `AudioCaptureSource.ownsProcess`). A process only gets an audio object once
    /// it first uses audio, and a saved process ID goes stale when an app restarts and can be
    /// reused by a different process, so taps resolve this at every start and while recording.
    static func processObjects(for source: AudioCaptureSource, appBundlePaths: [String]) -> [AudioObjectID] {
        guard source.bundleIdentifier != nil else { return [] }
        let myPID = ProcessInfo.processInfo.processIdentifier
        return ((try? AudioHardwareSystem.shared.processes) ?? []).compactMap { process in
            guard let pid = try? process.pid, pid != myPID else { return nil }
            let reported = (try? process.bundleID) ?? ""
            return source.ownsProcess(reportedBundleID: reported, executablePath: executablePath(of: pid),
                                      appBundlePaths: appBundlePaths) ? process.id : nil
        }
    }

    /// Where an app is installed, plus where its running copies launched from.
    static func appBundlePaths(for source: AudioCaptureSource) -> [String] {
        guard let bundleID = source.bundleIdentifier else { return [] }
        let urls = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).compactMap(\.bundleURL)
            + NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID)
        return Array(Set(urls.map { $0.resolvingSymlinksInPath().path }))
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    static func fetchCoreAudioProcessObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var objects = [AudioObjectID](repeating: 0, count: count)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &objects
        )
        guard status == noErr else { return [] }
        return objects
    }

    static func fetchPID(for processObjectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(processObjectID, &address, 0, nil, &size, &pid)
        return status == noErr ? pid : nil
    }

    static func processObjectID(forPID targetPID: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid = targetPID
        var objectID: AudioObjectID = kAudioObjectUnknown
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &outSize,
            &objectID
        )
        guard status == noErr, objectID != kAudioObjectUnknown else { return nil }
        return objectID
    }
}
