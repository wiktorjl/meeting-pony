import Foundation

/// An app that may be on a call: what the user knows it as, not the helper process that holds the microphone.
struct CallApp: Hashable, Sendable {
    var id: String
    var name: String

    /// A browser on the microphone may be on a call, or only dictating or recording a message.
    var isBrowser: Bool {
        Self.browsers.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    static let faceTime = CallApp(id: "com.apple.FaceTime", name: "FaceTime")

    private static let browsers = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "org.chromium.Chromium",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "com.microsoft.edgemac",
        "com.brave.Browser", "company.thebrowser.Browser", "company.thebrowser.dia", "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi", "com.duckduckgo.macos.browser", "app.zen-browser.zen", "com.kagi.kagimacOS",
        "ai.perplexity.comet", "com.openai.atlas",
    ]

    /// Apple software uses the microphone for Siri, dictation, Voice Memos, screen recording and more.
    /// Only these can be on a call.
    private static let appleCallApps: Set<String> = [
        faceTime.id, "com.apple.mobilephone", "com.apple.Safari", "com.apple.SafariTechnologyPreview",
    ]

    /// Recorders, audio tools and dictation apps, which hold the microphone without being on a call.
    private static let notCalls: Set<String> = [
        "com.obsproject.obs-studio", "org.audacityteam.audacity", "com.rogueamoeba.audiohijack", "com.rogueamoeba.Loopback",
        "com.rogueamoeba.soundsource", "com.ableton.live", "com.superduper.superwhisper", "com.electron.wispr-flow",
        "com.goodsnooze.MacWhisper", "ai.krisp.krispMac",
    ]

    /// The apps behind these processes, each once. `bundleID` reads the identifier of the app at a path.
    static func apps(using processes: [MicrophoneProcess], bundleID: (String) -> String? = bundleIdentifier) -> [CallApp] {
        var seen: Set<String> = []
        return processes.compactMap { app(for: $0, bundleID: bundleID) }.filter { seen.insert($0.id).inserted }
    }

    static func app(for process: MicrophoneProcess, bundleID: (String) -> String?) -> CallApp? {
        // FaceTime's audio runs in a system daemon.
        if process.bundleID == "com.apple.avconferenced" { return faceTime }
        // WebKit captures in a system process outside the browser. For anything else the responsible
        // app could mislead: a command run in Terminal would count as Terminal.
        let isWebKit = process.bundleID.hasPrefix("com.apple.WebKit.")
        guard let path = isWebKit ? process.responsiblePath : process.path, let appPath = outermostApp(in: path) else { return nil }
        // An iPhone app on the Mac is wrapped in a folder without its own Info.plist.
        let id = bundleID(appPath) ?? (isWebKit ? "" : process.bundleID)
        guard !id.isEmpty, id != "com.meetingpony.app", id != Bundle.main.bundleIdentifier, !notCalls.contains(id) else { return nil }
        if id.hasPrefix("com.apple."), !appleCallApps.contains(id) { return nil }
        // The name in the Finder. Bundle names can be unfamiliar: Visual Studio Code calls itself "Code".
        let file = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        return CallApp(id: id, name: id == "us.zoom.xos" ? "Zoom" : file)
    }

    /// Browsers and Electron apps nest their helpers' bundles inside their own.
    private static func outermostApp(in path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let end = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return "/" + parts[...end].joined(separator: "/")
    }

    static func bundleIdentifier(at path: String) -> String? {
        let info = CFBundleCopyInfoDictionaryInDirectory(URL(fileURLWithPath: path) as CFURL) as? [String: Any]
        return info?["CFBundleIdentifier"] as? String
    }
}
