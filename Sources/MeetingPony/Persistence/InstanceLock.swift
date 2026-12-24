import Darwin
import Foundation

/// Prevents two running copies of Meeting Pony from opening and overwriting the same store directory.
/// Uses a non-blocking exclusive `flock(2)` lock on `.meetingpony.lock` so the kernel automatically
/// releases the lock if a process crashes.
final class InstanceLock: @unchecked Sendable {
    static let lockFileName = ".meetingpony.lock"

    let fileURL: URL
    private let stateLock = NSLock()
    private var fd: Int32

    private init(fileURL: URL, fd: Int32) {
        self.fileURL = fileURL
        self.fd = fd
    }

    deinit {
        release()
    }

    static func lockFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(lockFileName)
    }

    /// Acquires an exclusive non-blocking lock in `directory`.
    /// Returns `nil` if another instance already holds the lock (or the lock file can't be opened).
    static func acquire(in directory: URL) -> InstanceLock? {
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let url = lockFileURL(in: directory)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }

        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }

        // Write our PID so a second launch can find and activate the running process.
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        let pidString = "\(getpid())\n"
        pidString.withCString { ptr in
            var remaining = strlen(ptr)
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, ptr.advanced(by: offset), remaining)
                if written <= 0 { break }
                remaining -= written
                offset += written
            }
        }

        return InstanceLock(fileURL: url, fd: fd)
    }

    /// Returns the PID recorded in the lock file if it corresponds to a currently running process.
    static func holderPID(in directory: URL) -> pid_t? {
        let url = lockFileURL(in: directory)
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = pid_t(trimmed), pid > 0 else { return nil }
        if kill(pid, 0) == 0 || errno == EPERM {
            return pid
        }
        return nil
    }

    /// Releases the lock and closes its file descriptor. Safe to call multiple times.
    func release() {
        stateLock.lock()
        let descriptor = fd
        fd = -1
        stateLock.unlock()

        guard descriptor >= 0 else { return }
        // Clear the PID while we still hold the exclusive lock, without unlinking the inode.
        _ = ftruncate(descriptor, 0)
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }
}
