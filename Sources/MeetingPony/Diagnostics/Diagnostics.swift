import Foundation

/// Diagnostic command-line modes and `MEETINGPONY_*` environment overrides are for development.
/// Distribution packages (`./scripts/package.sh`, which sets `DISTRIBUTION=1`) are built with
/// `MEETINGPONY_DISTRIBUTION`, so other software can't redirect where transcripts are saved,
/// start logs, or drive those modes through a released copy of the app.
enum Diagnostics {
    #if MEETINGPONY_DISTRIBUTION
    static let isEnabled = false
    #else
    static let isEnabled = true
    #endif

    /// A diagnostic environment variable, or nil in distribution builds.
    static func environment(_ name: String) -> String? {
        isEnabled ? ProcessInfo.processInfo.environment[name] : nil
    }
}
