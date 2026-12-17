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

    static let zoom = AudioCaptureSource(
        id: "zoom-call", name: "Zoom", subtitle: "Zoom call audio", iconName: "video.fill",
        bundleIdentifier: ZoomAudioActivity.client,
        isAllSystemAudio: false, isMicrophoneOnly: false, isKnownConferencingApp: true
    )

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

    /// The Core Audio process objects running these bundle IDs right now. Taps resolve them
    /// at every start: a saved process ID goes stale when an app restarts and can be reused
    /// by a different process.
    static func processObjects(bundleIDs: [String]) -> [AudioObjectID] {
        ((try? AudioHardwareSystem.shared.processes) ?? []).compactMap { process in
            guard let id = try? process.bundleID, bundleIDs.contains(id) else { return nil }
            return process.id
        }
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
