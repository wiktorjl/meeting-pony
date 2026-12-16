import AppKit
import CoreAudio
import Foundation

struct AudioCaptureSource: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let iconName: String
    let bundleIdentifier: String?
    let pid: pid_t?
    let audioProcessObjectID: AudioObjectID?
    let isAllSystemAudio: Bool
    let isMicrophoneOnly: Bool
    let isKnownConferencingApp: Bool

    static let zoom = AudioCaptureSource(
        id: "zoom-call", name: "Zoom", subtitle: "Zoom call audio", iconName: "video.fill",
        bundleIdentifier: ZoomAudioActivity.client, pid: nil, audioProcessObjectID: nil,
        isAllSystemAudio: false, isMicrophoneOnly: false, isKnownConferencingApp: true
    )

    static let allSystemAudio = AudioCaptureSource(
        id: "system-all",
        name: "All System Audio",
        subtitle: "Zoom, Google Meet, Teams, Browser & System Calls",
        iconName: "speaker.wave.3.fill",
        bundleIdentifier: nil,
        pid: nil,
        audioProcessObjectID: nil,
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
        pid: nil,
        audioProcessObjectID: nil,
        isAllSystemAudio: false,
        isMicrophoneOnly: true,
        isKnownConferencingApp: true
    )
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

    static func discoverSources() -> [AudioCaptureSource] {
        var result: [AudioCaptureSource] = [.allSystemAudio, .microphoneOnly]

        let myPID = ProcessInfo.processInfo.processIdentifier
        let processObjects = fetchCoreAudioProcessObjects()

        var pidToObjectID: [pid_t: AudioObjectID] = [:]
        for objID in processObjects {
            if let pid = fetchPID(for: objID), pid != myPID {
                pidToObjectID[pid] = objID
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

            let objID = pidToObjectID[app.processIdentifier]
            if let known = conferencingBundles[bundleID] {
                if seenBundleIDs.insert(bundleID).inserted {
                    conferencingApps.append(
                        AudioCaptureSource(
                            id: "app-\(bundleID)-\(app.processIdentifier)",
                            name: known.label,
                            subtitle: objID != nil ? "Active audio session" : "Running — tap ready",
                            iconName: known.icon,
                            bundleIdentifier: bundleID,
                            pid: app.processIdentifier,
                            audioProcessObjectID: objID,
                            isAllSystemAudio: false,
                            isMicrophoneOnly: false,
                            isKnownConferencingApp: true
                        )
                    )
                }
            } else if let objID, let localizedName = app.localizedName {
                if seenBundleIDs.insert(bundleID).inserted {
                    otherAudioApps.append(
                        AudioCaptureSource(
                            id: "app-\(bundleID)-\(app.processIdentifier)",
                            name: localizedName,
                            subtitle: "Active audio process",
                            iconName: "waveform",
                            bundleIdentifier: bundleID,
                            pid: app.processIdentifier,
                            audioProcessObjectID: objID,
                            isAllSystemAudio: false,
                            isMicrophoneOnly: false,
                            isKnownConferencingApp: false
                        )
                    )
                }
            }
        }

        conferencingApps.sort { $0.name < $1.name }
        otherAudioApps.sort { $0.name < $1.name }
        result.append(contentsOf: conferencingApps)
        result.append(contentsOf: otherAudioApps)
        return result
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
