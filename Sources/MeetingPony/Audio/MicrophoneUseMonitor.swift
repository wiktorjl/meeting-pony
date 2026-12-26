import CoreAudio
import Darwin
import Foundation

/// A process that is using a microphone.
struct MicrophoneProcess: Equatable, Sendable {
    var pid: pid_t
    var bundleID: String
    /// Its executable, or nil if it has already exited.
    var path: String?
    /// The executable of the app macOS holds responsible for it, which is how a system helper
    /// such as WebKit's is traced to the browser it works for.
    var responsiblePath: String?
}

/// Reports which other processes are using a microphone.
protocol MicrophoneUseMonitoring: AnyObject {
    /// Calls `onUpdate` on a private queue with the current state, then after every change.
    func start(onUpdate: @escaping @Sendable ([MicrophoneProcess]) -> Void)
    /// Reads the state again and always calls `onUpdate`.
    func refresh()
    func stop()
}

/// Watches Core Audio's process objects. It only reads their properties, which needs no permission
/// and opens no device. Every Core Audio call happens on its own queue, never on the main thread.
final class MicrophoneUseMonitor: MicrophoneUseMonitoring, @unchecked Sendable {
    /// Listeners report changes as they happen. This slow re-read only covers a notification that
    /// Core Audio didn't send.
    static let safetyInterval: DispatchTimeInterval = .seconds(15)

    private let queue = DispatchQueue(label: "com.meetingpony.microphone-use", qos: .utility)

    // Confined to `queue`:
    private var onUpdate: (@Sendable ([MicrophoneProcess]) -> Void)?
    private var systemListeners: [PropertyListener] = []
    private var processListeners: [AudioObjectID: PropertyListener] = [:]
    private var lastReported: [MicrophoneProcess]?
    private var safetyTimer: DispatchSourceTimer?

    deinit { safetyTimer?.cancel() }

    func start(onUpdate: @escaping @Sendable ([MicrophoneProcess]) -> Void) {
        queue.async { [self] in
            tearDown()
            self.onUpdate = onUpdate
            systemListeners = [
                PropertyListener(object: AudioDevices.system, selector: kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in
                    self?.read(always: false)
                },
                // Every process object is new after coreaudiod restarts.
                PropertyListener(object: AudioDevices.system, selector: kAudioHardwarePropertyServiceRestarted, queue: queue) { [weak self] in
                    self?.processListeners = [:]
                    self?.read(always: false)
                },
            ].compactMap { $0 }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.safetyInterval, repeating: Self.safetyInterval, leeway: .seconds(5))
            timer.setEventHandler { [weak self] in self?.read(always: false) }
            timer.resume()
            safetyTimer = timer
            read(always: true)
        }
    }

    func refresh() {
        queue.async { [weak self] in self?.read(always: true) }
    }

    func stop() {
        queue.async { [self] in tearDown() }
    }

    /// The number of processes being listened to, for tests.
    var listenedProcessCount: Int { queue.sync { processListeners.count } }

    private func tearDown() {
        onUpdate = nil
        safetyTimer?.cancel()
        safetyTimer = nil
        // Releasing a listener removes it.
        systemListeners = []
        processListeners = [:]
        lastReported = nil
    }

    private func read(always: Bool) {
        guard let onUpdate else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        guard let all = try? AudioHardwareSystem.shared.processes else {
            // Repeat the last known state instead of reporting that every call ended.
            if always { onUpdate(lastReported ?? []) }
            return
        }
        let others = all.filter { (try? $0.pid) != me }

        let current = Set(others.map(\.id))
        for gone in processListeners.keys where !current.contains(gone) { processListeners[gone] = nil }
        // Listen before reading, so a change in between isn't missed.
        for process in others where processListeners[process.id] == nil {
            // Core Audio never announces a change of `kAudioProcessPropertyIsRunningInput` itself (macOS 26.7).
            // It does announce the input devices in use, each time a process takes or releases the microphone.
            processListeners[process.id] = PropertyListener(
                object: process.id, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput, queue: queue
            ) { [weak self] in self?.read(always: false) }
        }

        let users = others.compactMap { process -> MicrophoneProcess? in
            guard (try? process.isRunningInput) == true, let pid = try? process.pid else { return nil }
            let responsible = Self.responsiblePID(for: pid)
            return MicrophoneProcess(pid: pid, bundleID: (try? process.bundleID) ?? "", path: Self.executablePath(of: pid),
                                     responsiblePath: responsible.flatMap(Self.executablePath))
        }.sorted { $0.pid < $1.pid }
        guard always || users != lastReported else { return }
        lastReported = users
        onUpdate(users)
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// The process macOS shows for this one in its privacy settings. Not in a public header, so it is
    /// looked up at run time: without it, only calls in Safari and other WebKit apps go unnoticed.
    private static let responsibility: (@convention(c) (pid_t) -> pid_t)? = {
        let anyImage = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let symbol = dlsym(anyImage, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let responsible = responsibility?(pid), responsible > 0 else { return nil }
        return responsible
    }
}
