import Foundation

/// Opt-in timing log. Enabled with env `MEETINGPONY_PERF_LOG=/path/to/file.log` in development
/// builds. Records how long transcription events wait before the UI applies them, and
/// main-thread stalls measured by a background heartbeat. It never records transcript text.
final class PerfLog: @unchecked Sendable {
    static let shared = PerfLog()

    private let handle: FileHandle?
    private let queue = DispatchQueue(label: "com.meetingpony.perflog")
    private var heartbeat: DispatchSourceTimer?
    private var outstanding: [TimeInterval] = []
    private var sampling = false
    let t0 = ProcessInfo.processInfo.systemUptime

    var isEnabled: Bool { handle != nil }

    private init() {
        // Owner-only, and never through a symlink someone else placed at the path.
        if let path = Diagnostics.environment("MEETINGPONY_PERF_LOG"),
           case let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600), fd >= 0 {
            fchmod(fd, 0o600)
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            handle = nil
        }
    }

    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func log(_ message: @autoclosure () -> String) {
        guard let handle else { return }
        let line = String(format: "%8.3f ", Self.now - t0) + message() + "\n"
        queue.async { handle.write(line.data(using: .utf8)!) }
    }

    /// Every 50 ms, posts a block to the main queue and logs if it took > 40 ms to run.
    func startMainThreadHeartbeat() {
        guard isEnabled, heartbeat == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let posted = Self.now
            self.outstanding.append(posted)
            DispatchQueue.main.async {
                let delay = Self.now - posted
                self.queue.async { self.outstanding.removeAll { $0 == posted } }
                if delay > 0.04 {
                    self.log(String(format: "MAIN_STALL %.0f ms", delay * 1000))
                }
            }
            // Watchdog: main thread stuck > 300 ms -> capture its stack once (diagnostics only)
            if let oldest = self.outstanding.first, Self.now - oldest > 0.3, !self.sampling,
               let dir = Diagnostics.environment("MEETINGPONY_STALL_SAMPLE_DIR") {
                self.sampling = true
                let out = "\(dir)/stall-\(Int((Self.now - self.t0) * 1000)).txt"
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                p.arguments = ["\(getpid())", "1", "1", "-mayDie", "-file", out]
                p.terminationHandler = { _ in self.queue.asyncAfter(deadline: .now() + 2) { self.sampling = false } }
                try? p.run()
                self.log("STALL_SAMPLE \(out)")
            }
        }
        timer.resume()
        heartbeat = timer
    }
}
