@preconcurrency import AVFoundation
import Foundation

/// Where saved recordings live. One compressed file per meeting, named after the meeting, plus the
/// uncompressed audio of a recording that is still running or was cut short.
///
/// Saving audio is off unless the user turns it on, so this folder normally doesn't exist.
struct AudioArchive: Sendable {
    let directory: URL

    init(rootDirectoryURL: URL) {
        directory = rootDirectoryURL.appendingPathComponent("audio", isDirectory: true)
    }

    func url(for meetingID: UUID) -> URL {
        directory.appendingPathComponent("\(meetingID.uuidString).m4a")
    }

    /// Samples are appended here while recording. The files have no header to complete, so
    /// everything written before a crash or power loss can still be used.
    func rawURL(for meetingID: UUID, channel: AudioChannel.Kind) -> URL {
        directory.appendingPathComponent("\(meetingID.uuidString).\(channel == .call ? "call" : "mic").pcm")
    }

    /// Recordings are for this account only, like the transcripts.
    func createDirectory() throws {
        let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: ownerOnly)
        try FileManager.default.setAttributes(ownerOnly, ofItemAtPath: directory.path)
    }

    private func meetingIDs(suffixes: [String]) -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.compactMap { name in
            suffixes.first(where: name.hasSuffix).flatMap { UUID(uuidString: String(name.dropLast($0.count))) }
        })
    }

    var savedMeetingIDs: Set<UUID> { meetingIDs(suffixes: [".m4a"]) }
    /// Recordings whose audio was never compressed, because the app quit or crashed first.
    var unfinishedMeetingIDs: Set<UUID> { meetingIDs(suffixes: [".call.pcm", ".mic.pcm"]) }

    private func deletedURL(for meetingID: UUID) -> URL {
        directory.appendingPathComponent("\(meetingID.uuidString).deleted.m4a")
    }

    func markDeleted(_ meetingID: UUID) throws {
        try? FileManager.default.removeItem(at: deletedURL(for: meetingID))
        try FileManager.default.moveItem(at: url(for: meetingID), to: deletedURL(for: meetingID))
    }

    /// Returns true if the audio was still there to bring back.
    func restoreDeleted(_ meetingID: UUID) -> Bool {
        (try? FileManager.default.moveItem(at: deletedURL(for: meetingID), to: url(for: meetingID))) != nil
    }

    /// Moves deleted audio to the Trash, or removes it on a volume that has none.
    func emptyDeleted(_ only: Set<UUID>? = nil) {
        for id in only ?? meetingIDs(suffixes: [".deleted.m4a"]) {
            let url = deletedURL(for: id)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) == nil {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func removeRaw(for meetingID: UUID) {
        for channel in [AudioChannel.Kind.call, .microphone] {
            try? FileManager.default.removeItem(at: rawURL(for: meetingID, channel: channel))
        }
    }

    /// Mixes both inputs into one compressed file and removes the uncompressed audio. The raw files
    /// are removed only once the finished file is in place, so a failure can be retried.
    /// Returns false when there was no audio.
    @discardableResult
    func finish(_ meetingID: UUID) throws -> Bool {
        let inputs = [AudioChannel.Kind.call, .microphone].compactMap {
            try? FileHandle(forReadingFrom: rawURL(for: meetingID, channel: $0))
        }
        defer { for input in inputs { try? input.close() } }
        let sampleRate = 16_000.0
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let partial = directory.appendingPathComponent("\(meetingID.uuidString).partial.m4a")
        try? FileManager.default.removeItem(at: partial)
        var written = 0
        do {
            // Closing the file writes its index, so it must be released before the move below.
            var file: AVAudioFile?
            let block = 16_000
            while true {
                try Task.checkCancellation()
                let count = try autoreleasepool { () throws -> Int in
                    var mixed = [Float](repeating: 0, count: block)
                    var frames = 0
                    for input in inputs {
                        let data = try input.read(upToCount: block * 2) ?? Data()
                        let samples = data.count / 2
                        data.withUnsafeBytes { raw in
                            for i in 0..<samples {
                                let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                                mixed[i] += Float(value) / 32_767
                            }
                        }
                        frames = max(frames, samples)
                    }
                    guard frames > 0 else { return 0 }
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                          let output = buffer.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
                    for i in 0..<frames { output[i] = max(-1, min(1, mixed[i])) }
                    buffer.frameLength = AVAudioFrameCount(frames)
                    if file == nil {
                        file = try AVAudioFile(forWriting: partial, settings: [
                            AVFormatIDKey: kAudioFormatMPEG4AAC,
                            AVSampleRateKey: sampleRate,
                            AVNumberOfChannelsKey: 1,
                            AVEncoderBitRateKey: 32_000
                        ], commonFormat: .pcmFormatFloat32, interleaved: false)
                    }
                    try file?.write(from: buffer)
                    return frames
                }
                if count == 0 { break }
                written += count
            }
            file = nil
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        guard written > 0 else {
            removeRaw(for: meetingID)
            return false
        }
        let destination = url(for: meetingID)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: destination)
        }
        removeRaw(for: meetingID)
        return true
    }
}

/// Saves what the recognizers hear, on the same timeline as the transcript, so a line's start time
/// is also its position in the recording. Pauses are left out and lost audio is silence in both.
final class SessionAudioRecorder: @unchecked Sendable {
    let meetingID: UUID
    private let archive: AudioArchive
    private let queue = DispatchQueue(label: "com.meetingpony.audio-recorder", qos: .utility)
    private let onFailure: @Sendable (Error) -> Void
    // Confined to `queue`:
    private var files: [AudioChannel.Kind: FileHandle] = [:]
    private var failed = false
    private var closed = false

    init(meetingID: UUID, archive: AudioArchive, onFailure: @escaping @Sendable (Error) -> Void) throws {
        self.meetingID = meetingID
        self.archive = archive
        self.onFailure = onFailure
        try archive.createDirectory()
    }

    /// Called on an input's delivery queue. Copies the samples, then writes them elsewhere so a slow
    /// disk never delays transcription. A write failure ends the saved audio, never the transcript.
    func append(_ buffer: AVAudioPCMBuffer, channel: AudioChannel.Kind) {
        guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        var pcm = [Int16](repeating: 0, count: count)
        for i in 0..<count {
            let value = samples[i]
            pcm[i] = value.isFinite ? Int16(max(-1, min(1, value)) * 32_767).littleEndian : 0
        }
        let data = pcm.withUnsafeBytes { Data($0) }
        queue.async { [self] in
            guard !failed, !closed else { return }
            do {
                try file(for: channel).write(contentsOf: data)
            } catch {
                failed = true
                onFailure(error)
            }
        }
    }

    private func file(for channel: AudioChannel.Kind) throws -> FileHandle {
        if let open = files[channel] { return open }
        let url = archive.rawURL(for: meetingID, channel: channel)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        files[channel] = handle
        return handle
    }

    /// Waits for queued audio to reach the disk and closes the files.
    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                closed = true
                for file in files.values { try? file.close() }
                files.removeAll()
                continuation.resume()
            }
        }
    }

    /// Drops the audio of a recording that never started.
    func discard() async {
        await close()
        archive.removeRaw(for: meetingID)
    }
}
