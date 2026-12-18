import Accelerate
import AVFoundation
import Foundation

/// Extracted acoustic voiceprint for a speech segment.
struct VoicePrint: Sendable {
    /// L2-normalized timbre vector (MFCC 1..12 + spectral centroid/rolloff + band ratios)
    let timbreVector: [Float]
    /// Median voiced fundamental frequency (Hz), if reliably detected
    let medianPitchHz: Float?
    /// Number of voiced frames analyzed
    let voicedFrameCount: Int
    /// Total voiced duration in seconds
    var voicedDuration: TimeInterval {
        Double(voicedFrameCount) * 0.016
    }
}

/// A stretch of transcript attributed to one speaker.
struct AttributedSpeech: Sendable {
    let speaker: SpeakerProfile
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
}

/// Real-time acoustic speaker diarizer using Accelerate (vDSP) FFT, Mel-filterbank MFCCs,
/// autocorrelation pitch (F0) tracking, and online cosine-similarity speaker clustering.
final class VoiceDiarizer: @unchecked Sendable {
    private struct SpeakerCluster {
        var profile: SpeakerProfile
        var centroid: [Float]
        var medianPitchHz: Float?
        var updateCount: Int
        var enrollment = EnrollmentAudio()
    }

    /// Aggregate short turns, then refine the first estimate as more speech arrives.
    /// At most three inferences per speaker, independent of meeting length.
    private struct EnrollmentAudio {
        static let initialSize = 40_000 // 2.5 seconds of voiced audio
        static let limit = 128_000 // 8 seconds
        var through = 0
        var audio: [Float] = []
        var nextSize = initialSize

        mutating func add(_ voiced: [Float]) -> [Float]? {
            audio.append(contentsOf: voiced.prefix(Self.limit - audio.count))
            guard audio.count >= nextSize else { return nil }
            let clip = audio
            if audio.count == Self.limit {
                audio = []
                nextSize = 0
            } else {
                nextSize = audio.count < 80_000 ? 80_000 : Self.limit
            }
            return clip
        }

        /// Emits accumulated audio at the end of a recording for speakers who never
        /// reached `initialSize`, provided enough clear voiced speech was heard.
        mutating func flush(minSamples: Int) -> [Float]? {
            guard nextSize == Self.initialSize, audio.count >= minSamples else { return nil }
            let clip = audio
            audio = []
            nextSize = 0
            return clip
        }
    }

    private let lock = NSLock()
    private let sampleRate: Double = 16_000
    private let maxStoredSamples = 16_000 * 600 // Keep up to 10 minutes of 16kHz audio (~38 MB max)
    private var samples: [Float] = []
    private var bufferStartSampleIndex: Int = 0
    private var totalSamplesAppended: Int = 0

    private var clusters: [SpeakerCluster] = []
    private var lastAssignedSpeakerId: UUID?

    // Precomputed DSP resources for 512-point FFT & 24-band Mel filterbank
    private let fftSize = 512
    private let hopSize = 256
    private let numMelBands = 24
    private let numMFCC = 12 // C1..C12 (skipping C0 energy)
    private let hannWindow: [Float]
    private let melFilterbank: [[Float]]
    private let dctMatrix: [[Float]]
    private let fftSetup: FFTSetup?

    /// Cosine + pitch match threshold for assigning to an existing speaker cluster
    var similarityThreshold: Float = 0.87
    /// Minimum voiced duration (seconds) required to create a new speaker cluster
    var minVoicedDurationForNewSpeaker: TimeInterval = 1.35
    var maxSpeakers: Int = 8

    // Neural (WeSpeaker) embedding mode, chosen at `reset()` when the model is loaded.
    private(set) var usesNeuralEmbeddings = false
    /// Cosine similarity at/above which a segment joins an existing speaker (neural mode).
    var neuralAssignThreshold: Float = 0.45
    /// Minimum voiced seconds before a segment may create a new speaker (neural mode).
    var neuralMinVoicedForNewSpeaker: TimeInterval = 1.6
    private let debugScores = Diagnostics.environment("MEETINGPONY_DIARIZE_DEBUG") == "1"

    // Streaming speaker-activity mode (preferred): frame-level "who is speaking" from Nemotron 3.
    private var activity: SpeakerActivityStream?
    private var slotClusters: [Int: Int] = [:]
    var usesSpeakerActivityModel: Bool {
        lock.lock(); defer { lock.unlock() }
        return activity != nil
    }
    var labelPrefix: String = "Speaker"
    var paletteOffset: Int = 0

    init() {
        // Precompute Hann window
        var win = [Float](repeating: 0, count: 512)
        vDSP_hann_window(&win, vDSP_Length(512), Int32(vDSP_HANN_NORM))
        self.hannWindow = win

        self.fftSetup = vDSP_create_fftsetup(vDSP_Length(9), FFTRadix(kFFTRadix2)) // 2^9 = 512
        self.melFilterbank = Self.buildMelFilterbank(
            sampleRate: 16_000,
            fftSize: 512,
            numBands: 24,
            minFreq: 80,
            maxFreq: 7600
        )
        self.dctMatrix = Self.buildDCTMatrix(numBands: 24, numCoeffs: 12)
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        samples.removeAll(keepingCapacity: true)
        bufferStartSampleIndex = 0
        totalSamplesAppended = 0
        clusters.removeAll()
        lastAssignedSpeakerId = nil
        usesNeuralEmbeddings = NeuralSpeakerEmbedder.shared.isReady
        slotClusters.removeAll()
        activity = SpeakerActivityModelStore.shared.loadedModels.map { SpeakerActivityStream(models: $0) }
    }

    /// Flushes buffered audio through the streaming model (call once capture has stopped).
    func finishInput() {
        lock.lock(); let stream = activity; lock.unlock()
        stream?.finishInput()
    }

    /// Called after the attribution queues have drained. Only the session's
    /// numerical voiceprints are needed to enroll a speaker after Stop.
    func discardAudio() {
        lock.lock()
        defer { lock.unlock() }
        samples = []
        clusters.removeAll()
        slotClusters.removeAll()
        activity = nil
    }

    /// Ingests a 16kHz Float32 mono audio buffer into the timestamped ring buffer.
    func appendAudio(_ buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        let ptr = UnsafeBufferPointer(start: channelData, count: count)
        lock.lock()
        defer { lock.unlock() }
        activity?.append(ptr)
        samples.append(contentsOf: ptr)
        totalSamplesAppended += count

        // Trim in 60 s chunks so we don't copy the whole 10-minute buffer on every audio callback
        if samples.count > maxStoredSamples + 16_000 * 60 {
            let overflow = samples.count - maxStoredSamples
            samples.removeFirst(overflow)
            bufferStartSampleIndex += overflow
        }
    }

    /// Returns all currently discovered remote speaker profiles.
    func allSpeakers() -> [SpeakerProfile] {
        lock.lock()
        defer { lock.unlock() }
        return clusters.map(\.profile)
    }

    /// Updates a speaker's display label inside the diarizer so future lookups reflect it.
    func renameSpeaker(id: UUID, newLabel: String) {
        lock.lock()
        defer { lock.unlock() }
        if let idx = clusters.firstIndex(where: { $0.profile.id == id }) {
            clusters[idx].profile.label = newLabel
        }
    }

    /// Never use the previous turn as evidence for a new caption. The activity
    /// model is usually a second behind the recognizer when a speaker starts.
    func predictLiveSpeaker(startTime: TimeInterval, endTime: TimeInterval) -> SpeakerProfile? {
        lock.lock()
        if let stream = activity {
            lock.unlock()
            let end = min(endTime, stream.coveredSeconds)
            guard end > startTime else { return nil }
            let mass = stream.slotMass(from: max(startTime, end - 0.8), to: end)
            lock.lock()
            defer { lock.unlock() }
            if let best = mass.indices.max(by: { mass[$0] < mass[$1] }), mass[best] >= 0.08 {
                return clusters[clusterIndexLocked(forSlot: best)].profile
            }
            return nil
        }
        // Copy audio under the lock, run DSP without it so audio callbacks never wait on FFT work
        let neural = usesNeuralEmbeddings
        let slice = sliceLocked(startTime: max(startTime, endTime - (neural ? 2.0 : 1.4)), endTime: endTime)
        lock.unlock()
        if neural {
            return predictLiveSpeakerNeural(slice: slice)
        }
        let voicePrint = extractVoicePrint(from: slice)

        lock.lock()
        defer { lock.unlock() }
        if let vp = voicePrint, vp.voicedFrameCount >= 8, !clusters.isEmpty {
            if let best = bestClusterLocked(for: vp), best.score >= similarityThreshold - 0.06 {
                return clusters[best.index].profile
            }
        }

        return nil
    }

    /// Assigns (or creates) a speaker for a finalized transcript segment using its exact audio time range.
    func assignSpeaker(startTime: TimeInterval, endTime: TimeInterval) -> SpeakerProfile {
        lock.lock()
        let neural = usesNeuralEmbeddings
        let slice = sliceLocked(startTime: startTime, endTime: endTime)
        lock.unlock()
        if neural {
            return assignSpeakerNeural(slice: slice, duration: max(0.2, endTime - startTime))
        }
        let voicePrint = extractVoicePrint(from: slice)

        lock.lock()
        defer { lock.unlock() }
        let duration = max(0.2, endTime - startTime)

        // If we have no reliable voiced audio (very short interjection or noise)
        guard let vp = voicePrint, vp.voicedFrameCount >= 6 else {
            if let lastId = lastAssignedSpeakerId,
               let idx = clusters.firstIndex(where: { $0.profile.id == lastId }) {
                clusters[idx].profile.segmentCount += 1
                clusters[idx].profile.totalSpeakingSeconds += duration
                return clusters[idx].profile
            }
            if !clusters.isEmpty {
                clusters[0].profile.segmentCount += 1
                clusters[0].profile.totalSpeakingSeconds += duration
                lastAssignedSpeakerId = clusters[0].profile.id
                return clusters[0].profile
            }
            let created = createClusterLocked(voicePrint: nil)
            clusters[0].profile.segmentCount = 1
            clusters[0].profile.totalSpeakingSeconds = duration
            lastAssignedSpeakerId = created.profile.id
            return clusters[0].profile
        }

        // If first cluster was a placeholder without voiceprint, initialize it now
        if clusters.count == 1 && clusters[0].updateCount == 0 {
            clusters[0].centroid = vp.timbreVector
            clusters[0].medianPitchHz = vp.medianPitchHz
            clusters[0].updateCount = 1
            clusters[0].profile.segmentCount += 1
            clusters[0].profile.totalSpeakingSeconds += duration
            lastAssignedSpeakerId = clusters[0].profile.id
            return clusters[0].profile
        }

        if let best = bestClusterLocked(for: vp) {
            // Require sufficient voiced speech before spawning a brand-new speaker cluster,
            // so short phrases like "Thanks, team." or "I can take that." match an existing speaker instead.
            let canCreateNew = clusters.count < maxSpeakers && vp.voicedDuration >= minVoicedDurationForNewSpeaker
            if best.score >= similarityThreshold || !canCreateNew {
                // Update cluster centroid via EMA when segment is substantive
                if vp.voicedDuration >= 0.9 && best.score >= similarityThreshold - 0.03 {
                    let alpha: Float = min(0.25, 1.0 / Float(clusters[best.index].updateCount + 2))
                    clusters[best.index].centroid = blendAndNormalize(
                        old: clusters[best.index].centroid,
                        new: vp.timbreVector,
                        alpha: alpha
                    )
                    if let newPitch = vp.medianPitchHz {
                        if let oldPitch = clusters[best.index].medianPitchHz {
                            clusters[best.index].medianPitchHz = oldPitch * (1 - alpha) + newPitch * alpha
                        } else {
                            clusters[best.index].medianPitchHz = newPitch
                        }
                    }
                    clusters[best.index].updateCount += 1
                }
                clusters[best.index].profile.segmentCount += 1
                clusters[best.index].profile.totalSpeakingSeconds += duration
                lastAssignedSpeakerId = clusters[best.index].profile.id
                return clusters[best.index].profile
            }
        }

        // Create a new speaker cluster
        let newIdx = clusters.count
        _ = createClusterLocked(voicePrint: vp)
        clusters[newIdx].profile.segmentCount = 1
        clusters[newIdx].profile.totalSpeakingSeconds = duration
        lastAssignedSpeakerId = clusters[newIdx].profile.id
        return clusters[newIdx].profile
    }

    // MARK: - Word-Level Speaker Attribution

    /// Called on the channel's serial attribution queue for finalized speech only.
    /// Never substitute the latest audio when a file import outruns the ring buffer.
    func profileSamples(for pieces: [AttributedSpeech]) -> [UUID: VoiceEmbedding] {
        guard NeuralSpeakerEmbedder.shared.isReady else { return [:] }
        var result: [UUID: VoiceEmbedding] = [:]
        for piece in pieces {
            let id = piece.speaker.id
            lock.lock()
            guard let index = clusters.firstIndex(where: { $0.profile.id == id }),
                  clusters[index].enrollment.nextSize > 0 else { lock.unlock(); continue }
            let start = max(Int(piece.startTime * sampleRate), clusters[index].enrollment.through, bufferStartSampleIndex)
            let end = min(Int(piece.endTime * sampleRate), bufferStartSampleIndex + samples.count)
            guard end > start else { lock.unlock(); continue }
            clusters[index].enrollment.through = end
            let audio = Array(samples[(start - bufferStartSampleIndex)..<(end - bufferStartSampleIndex)])
            let stream = activity
            let slot = slotClusters.first(where: { $0.value == index })?.key
            lock.unlock()

            let isolated: [Float]
            if let stream {
                guard let slot else { continue }
                isolated = stream.isolatedSpeech(in: audio, startSample: start, slot: slot)
            } else {
                isolated = audio
            }
            let voiced = Self.voicedAudio(isolated)
            lock.lock()
            let clip = clusters.firstIndex(where: { $0.profile.id == id }).flatMap {
                clusters[$0].enrollment.add(voiced)
            }
            lock.unlock()
            if let clip, let vector = NeuralSpeakerEmbedder.shared.embed(clip),
               let sample = VoiceEmbedding(vector) {
                result[id] = sample
            }
        }
        return result
    }

    /// Extracts voiceprints at the end of capture for speakers who spoke less than 2.5 s
    /// of isolated voiced audio (down to `minSamples`, default 1.0 s) so short recordings
    /// and brief speakers can still be recognized and remembered.
    func flushProfileSamples(minSamples: Int = 16_000) -> [UUID: VoiceEmbedding] {
        guard NeuralSpeakerEmbedder.shared.isReady else { return [:] }
        lock.lock()
        var pendingClips: [(UUID, [Float])] = []
        for idx in clusters.indices {
            if let clip = clusters[idx].enrollment.flush(minSamples: minSamples) {
                pendingClips.append((clusters[idx].profile.id, clip))
            }
        }
        lock.unlock()

        var result: [UUID: VoiceEmbedding] = [:]
        for (id, clip) in pendingClips {
            if let vector = NeuralSpeakerEmbedder.shared.embed(clip),
               let sample = VoiceEmbedding(vector) {
                result[id] = sample
            }
        }
        return result
    }

    /// Attributes a finalized sentence to speakers word by word, splitting it where the speaker changes.
    /// Falls back to whole-sentence voiceprint matching when the streaming model isn't available.
    func assignSpeakers(for event: LiveTranscriptionEvent) -> [AttributedSpeech] {
        lock.lock(); let sf = activity; lock.unlock()
        guard let sf else {
            let sp = assignSpeaker(startTime: event.startTime, endTime: event.endTime)
            return [AttributedSpeech(speaker: sp, text: event.text, startTime: event.startTime, endTime: event.endTime)]
        }
        sf.waitForCoverage(through: event.endTime + 0.1, timeout: 1.5)
        return assignSpeakers(for: event, slotMass: sf.slotMass(from:to:))
    }

    /// The activity model returns seconds of speech per speaker for a given time range.
    func assignSpeakers(for event: LiveTranscriptionEvent,
                        slotMass: (TimeInterval, TimeInterval) -> [Float]) -> [AttributedSpeech] {
        var words = event.words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if words.isEmpty { words = [TimedWord(text: event.text, start: event.startTime, end: event.endTime)] }

        func argmax(_ m: [Float]) -> (Int, Float)? {
            guard let i = m.indices.max(by: { m[$0] < m[$1] }) else { return nil }
            return (i, m[i])
        }
        // 1. Most likely speaker for each word (widening the window for very short or missed words).
        //    Mass is seconds of detected speech, so 0.25 × duration = speaking for a quarter of the word.
        var slots: [Int?] = words.map { w in
            let duration = Float(max(0.02, w.end - w.start))
            if let (k, v) = argmax(slotMass(w.start, w.end)), v / duration >= 0.25 { return k }
            if let (k, v) = argmax(slotMass(w.start - 0.4, w.end + 0.4)), v >= 0.08 { return k }
            return nil
        }
        // 2. Words nobody was detected on inherit from their neighbours
        if slots.allSatisfy({ $0 == nil }) {
            var fallback: Int?
            if let (k, v) = argmax(slotMass(event.startTime - 0.5, event.endTime + 0.5)), v >= 0.08 {
                fallback = k
            } else {
                lock.lock()
                if let lastId = lastAssignedSpeakerId, let ci = clusters.firstIndex(where: { $0.profile.id == lastId }) {
                    fallback = slotClusters.first(where: { $0.value == ci })?.key
                }
                lock.unlock()
            }
            slots = Array(repeating: fallback ?? 0, count: words.count)
        }
        var lastSeen: Int?
        for i in slots.indices { if let s = slots[i] { lastSeen = s } else { slots[i] = lastSeen } }
        lastSeen = nil
        for i in slots.indices.reversed() { if let s = slots[i] { lastSeen = s } else { slots[i] = lastSeen } }
        var resolved = slots.map { $0 ?? 0 }

        // 3. Smooth uncertain short flips, but keep a clearly voiced "yes" or "no"
        // even when Speech puts the question and reply in the same sentence.
        typealias Run = (slot: Int, lo: Int, hi: Int)
        func dur(_ r: Run) -> Double { words[r.hi].end - words[r.lo].start }
        func needsSmoothing(_ r: Run) -> Bool {
            let duration = Float(dur(r))
            guard duration < 0.5, r.hi - r.lo < 2 else { return false }
            let mass = slotMass(words[r.lo].start, words[r.hi].end)
            guard mass.indices.contains(r.slot) else { return true }
            let clearVoice = mass[r.slot] >= max(0.12, duration * 0.65)
            let competingVoice = mass.indices.contains { $0 != r.slot && mass[$0] > duration * 0.25 }
            return !clearVoice || competingVoice
        }
        while true {
            var runs: [Run] = []
            for (i, s) in resolved.enumerated() {
                if let last = runs.last, last.slot == s { runs[runs.count - 1].hi = i } else { runs.append((s, i, i)) }
            }
            guard runs.count > 1 else { break }
            guard let weak = runs.indices.filter({ needsSmoothing(runs[$0]) })
                .min(by: { dur(runs[$0]) < dur(runs[$1]) }) else { break }
            let left = weak > 0 ? runs[weak - 1] : nil
            let right = weak < runs.count - 1 ? runs[weak + 1] : nil
            let target: Int
            if let l = left, let r = right { target = dur(l) >= dur(r) ? l.slot : r.slot } else { target = (left ?? right)!.slot }
            for i in runs[weak].lo...runs[weak].hi { resolved[i] = target }
        }

        // 4. Group consecutive words per speaker
        var pieces: [(slot: Int, words: [TimedWord])] = []
        for (w, s) in zip(words, resolved) {
            if let last = pieces.last, last.slot == s { pieces[pieces.count - 1].words.append(w) } else { pieces.append((s, [w])) }
        }

        lock.lock()
        defer { lock.unlock() }
        var out: [AttributedSpeech] = []
        for p in pieces {
            let text = p.words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = p.words.first!.start, end = p.words.last!.end
            let ci = clusterIndexLocked(forSlot: p.slot)
            clusters[ci].profile.segmentCount += 1
            clusters[ci].profile.totalSpeakingSeconds += max(0.2, end - start)
            lastAssignedSpeakerId = clusters[ci].profile.id
            out.append(AttributedSpeech(speaker: clusters[ci].profile, text: text, startTime: start, endTime: end))
        }
        if debugScores {
            NSLog("speaker-activity %.1f-%.1f slots=%@", event.startTime, event.endTime, resolved.map(String.init).joined())
        }
        return out
    }

    /// Speaker profile for a speaker-activity model output slot, created (numbered by first appearance) on demand.
    private func clusterIndexLocked(forSlot slot: Int) -> Int {
        if let ci = slotClusters[slot] { return ci }
        // Reuse an unused placeholder (e.g. "Speaker 1" created before anyone spoke)
        if let placeholder = clusters.indices.first(where: { idx in !slotClusters.values.contains(idx) && clusters[idx].profile.segmentCount == 0 }) {
            slotClusters[slot] = placeholder
            return placeholder
        }
        let ci = clusters.count
        _ = createClusterLocked(voicePrint: nil)
        slotClusters[slot] = ci
        return ci
    }

    // MARK: - Neural Embedding Clustering

    private func assignSpeakerNeural(slice: [Float], duration: TimeInterval) -> SpeakerProfile {
        let voiced = Self.voicedAudio(slice)
        let voicedSeconds = Double(voiced.count) / sampleRate
        let embedding = voicedSeconds >= 0.6 ? NeuralSpeakerEmbedder.shared.embed(voiced) : nil

        lock.lock()
        defer { lock.unlock() }

        func credit(_ idx: Int) -> SpeakerProfile {
            clusters[idx].profile.segmentCount += 1
            clusters[idx].profile.totalSpeakingSeconds += duration
            lastAssignedSpeakerId = clusters[idx].profile.id
            return clusters[idx].profile
        }

        guard let emb = embedding else {
            // Too short / unvoiced to identify: keep it with whoever spoke last
            if let lastId = lastAssignedSpeakerId, let idx = clusters.firstIndex(where: { $0.profile.id == lastId }) {
                return credit(idx)
            }
            if clusters.isEmpty { _ = createClusterLocked(voicePrint: nil) }
            return credit(0)
        }

        // First real voiceprint initializes the placeholder "Speaker 1"
        if clusters.count == 1 && clusters[0].updateCount == 0 {
            clusters[0].centroid = emb
            clusters[0].updateCount = 1
            return credit(0)
        }
        if clusters.isEmpty {
            _ = createClusterLocked(voicePrint: nil)
            clusters[0].centroid = emb
            clusters[0].updateCount = 1
            return credit(0)
        }

        var bestIdx = 0
        var bestScore: Float = -2
        for (i, c) in clusters.enumerated() where c.centroid.count == emb.count {
            let sc = cosineSimilarity(emb, c.centroid)
            if sc > bestScore { bestScore = sc; bestIdx = i }
        }
        if debugScores {
            let all = clusters.map { c in c.centroid.count == emb.count ? String(format: "%.2f", cosineSimilarity(emb, c.centroid)) : "-" }
            NSLog("diarize voiced=%.1fs scores=%@", voicedSeconds, all.joined(separator: ","))
        }

        let canCreateNew = clusters.count < maxSpeakers && voicedSeconds >= neuralMinVoicedForNewSpeaker
        if bestScore >= neuralAssignThreshold || !canCreateNew {
            // Running-mean centroid update from confident, substantial segments
            if bestScore >= neuralAssignThreshold + 0.12 && voicedSeconds >= 1.0 {
                let n = Float(min(clusters[bestIdx].updateCount, 20))
                var blended = [Float](repeating: 0, count: emb.count)
                for i in 0..<emb.count { blended[i] = (clusters[bestIdx].centroid[i] * n + emb[i]) / (n + 1) }
                clusters[bestIdx].centroid = l2Normalize(blended)
                clusters[bestIdx].updateCount += 1
            }
            return credit(bestIdx)
        }

        let newIdx = clusters.count
        _ = createClusterLocked(voicePrint: nil)
        clusters[newIdx].centroid = emb
        clusters[newIdx].updateCount = 1
        return credit(newIdx)
    }

    private func predictLiveSpeakerNeural(slice: [Float]) -> SpeakerProfile? {
        let voiced = Self.voicedAudio(slice)
        let embedding = voiced.count >= 12_000 ? NeuralSpeakerEmbedder.shared.embed(voiced) : nil

        lock.lock()
        defer { lock.unlock() }
        if let emb = embedding {
            var bestIdx = -1
            var bestScore: Float = -2
            for (i, c) in clusters.enumerated() where c.centroid.count == emb.count {
                let sc = cosineSimilarity(emb, c.centroid)
                if sc > bestScore { bestScore = sc; bestIdx = i }
            }
            if bestIdx >= 0, bestScore >= neuralAssignThreshold {
                return clusters[bestIdx].profile
            }
        }
        return nil
    }

    /// Keeps only voiced 20 ms frames (adaptive energy gate) so silence doesn't dilute the voiceprint.
    static func voicedAudio(_ audio: [Float]) -> [Float] {
        let frame = 320
        guard audio.count >= frame else { return [] }
        let n = audio.count / frame
        var rms = [Float](repeating: 0, count: n)
        var maxRMS: Float = 0
        audio.withUnsafeBufferPointer { buf in
            for f in 0..<n {
                var ms: Float = 0
                vDSP_measqv(buf.baseAddress! + f * frame, 1, &ms, vDSP_Length(frame))
                rms[f] = sqrt(ms)
                maxRMS = max(maxRMS, rms[f])
            }
        }
        guard maxRMS > 0.002 else { return [] }
        let gate = max(0.0025, maxRMS * 0.1)
        var out: [Float] = []
        out.reserveCapacity(audio.count)
        for f in 0..<n where rms[f] >= gate {
            out.append(contentsOf: audio[(f * frame)..<((f + 1) * frame)])
        }
        return out
    }

    // MARK: - Clustering Internals

    private func createClusterLocked(voicePrint: VoicePrint?) -> SpeakerCluster {
        let index = clusters.count
        let colorHex = SpeakerProfile.palette[(index + paletteOffset) % SpeakerProfile.palette.count]
        let profile = SpeakerProfile(
            label: "\(labelPrefix) \(index + 1)",
            colorHex: colorHex,
            isLocalUser: false,
            segmentCount: 0,
            totalSpeakingSeconds: 0
        )
        let cluster = SpeakerCluster(
            profile: profile,
            centroid: voicePrint?.timbreVector ?? [],
            medianPitchHz: voicePrint?.medianPitchHz,
            updateCount: voicePrint == nil ? 0 : 1
        )
        clusters.append(cluster)
        return cluster
    }

    private func bestClusterLocked(for vp: VoicePrint) -> (index: Int, score: Float)? {
        guard !clusters.isEmpty else { return nil }
        var bestIdx = -1
        var bestScore: Float = -10

        for (idx, cluster) in clusters.enumerated() {
            guard !cluster.centroid.isEmpty else { continue }
            let timbreSim = cosineSimilarity(vp.timbreVector, cluster.centroid)

            var combinedScore = timbreSim
            if let p1 = vp.medianPitchHz, let p2 = cluster.medianPitchHz, p1 > 50, p2 > 50 {
                // Semitone distance between pitches: 12 * |log2(p1/p2)|
                let semitoneDiff = abs(12.0 * log2(p1 / p2))
                // 0 semitones -> 1.0, 3 semitones -> ~0.88, 7+ semitones -> ~0.45
                let pitchSim = exp(-(semitoneDiff * semitoneDiff) / 36.0)
                combinedScore = 0.72 * timbreSim + 0.28 * pitchSim
            }

            if combinedScore > bestScore {
                bestScore = combinedScore
                bestIdx = idx
            }
        }

        guard bestIdx >= 0 else { return nil }
        return (bestIdx, bestScore)
    }

    private func sliceLocked(startTime: TimeInterval, endTime: TimeInterval) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let startAbs = Int(max(0, startTime) * sampleRate)
        let endAbs = Int(max(startTime + 0.2, endTime) * sampleRate)

        let relStart = max(0, startAbs - bufferStartSampleIndex)
        let relEnd = min(samples.count, max(relStart, endAbs - bufferStartSampleIndex))

        if relEnd - relStart >= fftSize {
            return Array(samples[relStart..<relEnd])
        }

        // Fallback: take latest window if timestamps drifted slightly ahead of buffer
        let tailCount = min(samples.count, Int(sampleRate * 2.5))
        guard tailCount >= fftSize else { return [] }
        return Array(samples[(samples.count - tailCount)..<samples.count])
    }

    // MARK: - Acoustic Feature Extraction (vDSP FFT + MFCC + Pitch F0)

    func extractVoicePrint(from audio: [Float]) -> VoicePrint? {
        guard audio.count >= fftSize, let fftSetup else { return nil }

        // Compute frame RMS energies first to establish adaptive VAD threshold
        let numFrames = (audio.count - fftSize) / hopSize + 1
        guard numFrames > 0 else { return nil }

        var frameEnergies = [Float](repeating: 0, count: numFrames)
        var maxEnergy: Float = 0

        for f in 0..<numFrames {
            let offset = f * hopSize
            var meanSq: Float = 0
            audio.withUnsafeBufferPointer { buf in
                vDSP_measqv(buf.baseAddress! + offset, 1, &meanSq, vDSP_Length(fftSize))
            }
            let rms = sqrt(meanSq)
            frameEnergies[f] = rms
            if rms > maxEnergy { maxEnergy = rms }
        }

        // Lower floor so quieter speech from another laptop's speakers across a desk is still voiceprinted reliably
        guard maxEnergy > 0.002 else { return nil }
        let vadThreshold = max(0.0025, maxEnergy * 0.18)

        let halfFFT = fftSize / 2
        var realPart = [Float](repeating: 0, count: halfFFT)
        var imagPart = [Float](repeating: 0, count: halfFFT)
        var windowed = [Float](repeating: 0, count: fftSize)
        var magnitudes = [Float](repeating: 0, count: halfFFT)
        var melEnergies = [Float](repeating: 0, count: numMelBands)

        var mfccSum = [Float](repeating: 0, count: numMFCC)
        var mfccSqSum = [Float](repeating: 0, count: numMFCC)
        var centroidSum: Float = 0
        var rolloffSum: Float = 0
        var lowHighRatioSum: Float = 0
        var pitchEstimates: [Float] = []
        var voicedCount = 0

        for f in 0..<numFrames {
            guard frameEnergies[f] >= vadThreshold else { continue }
            let offset = f * hopSize

            // Pre-emphasis filter (y[n] = x[n] - 0.97*x[n-1]) + Hann window
            windowed[0] = audio[offset] * hannWindow[0]
            for i in 1..<fftSize {
                let preEmph = audio[offset + i] - 0.97 * audio[offset + i - 1]
                windowed[i] = preEmph * hannWindow[i]
            }

            // Real FFT via vDSP
            realPart.withUnsafeMutableBufferPointer { rPtr in
                imagPart.withUnsafeMutableBufferPointer { iPtr in
                    var splitComplex = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                    windowed.withUnsafeBufferPointer { wPtr in
                        wPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfFFT) { complexPtr in
                            vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfFFT))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &splitComplex, 1, vDSP_Length(9), FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&splitComplex, 1, &magnitudes, 1, vDSP_Length(halfFFT))
                }
            }

            // Compute spectral centroid, rolloff, and band balance
            var totalMag: Float = 1e-9
            var weightedFreq: Float = 0
            var lowBandEnergy: Float = 1e-9
            var highBandEnergy: Float = 1e-9
            let binHz = Float(sampleRate) / Float(fftSize)

            for k in 1..<halfFFT {
                let power = magnitudes[k]
                let freq = Float(k) * binHz
                totalMag += power
                weightedFreq += freq * power
                if freq < 1000 { lowBandEnergy += power }
                else if freq > 2200 { highBandEnergy += power }
            }

            let centroid = (weightedFreq / totalMag) / 4000.0
            centroidSum += min(2.0, centroid)

            // 85% spectral rolloff
            let rolloffTarget = totalMag * 0.85
            var cumPower: Float = 0
            var rolloffFreq: Float = 4000
            for k in 1..<halfFFT {
                cumPower += magnitudes[k]
                if cumPower >= rolloffTarget {
                    rolloffFreq = Float(k) * binHz
                    break
                }
            }
            rolloffSum += min(2.0, rolloffFreq / 5000.0)
            lowHighRatioSum += log10(lowBandEnergy / highBandEnergy)

            // Log Mel-filterbank energies
            for b in 0..<numMelBands {
                var bandEnergy: Float = 1e-9
                let weights = melFilterbank[b]
                for k in 0..<halfFFT {
                    bandEnergy += magnitudes[k] * weights[k]
                }
                melEnergies[b] = log(bandEnergy)
            }

            // DCT-II -> MFCC C1..C12
            for c in 0..<numMFCC {
                var val: Float = 0
                let row = dctMatrix[c]
                for b in 0..<numMelBands {
                    val += melEnergies[b] * row[b]
                }
                mfccSum[c] += val
                mfccSqSum[c] += val * val
            }

            // Pitch (F0) via normalized autocorrelation on raw (un-preemphasized) frame
            if let f0 = estimateFramePitch(audio: audio, offset: offset, length: fftSize) {
                pitchEstimates.append(f0)
            }

            voicedCount += 1
        }

        guard voicedCount >= 6 else { return nil }
        let n = Float(voicedCount)

        // Assemble zero-centered voiceprint feature vector so positive DC offsets don't inflate cosine similarity:
        // Emphasize MFCC C2..C12 (vocal-tract formants & timbre) while keeping C1 gently weighted.
        var vector: [Float] = []
        vector.reserveCapacity(numMFCC + 7)

        for c in 0..<numMFCC {
            let mean = mfccSum[c] / n
            let weight: Float
            if c == 0 {
                weight = 0.45 // C1 is coarse spectral slope; keep mild so formants dominate
            } else if c < 6 {
                weight = 1.15
            } else {
                weight = 1.35 // Higher cepstral coefficients distinguish individual vocal tracts
            }
            vector.append(mean * weight)
        }
        for c in 1..<5 {
            let mean = mfccSum[c] / n
            let variance = max(0, (mfccSqSum[c] / n) - (mean * mean))
            vector.append((sqrt(variance) - 1.5) * 0.4)
        }
        // Center spectral descriptors around typical human speech averages
        vector.append(((centroidSum / n) - 0.38) * 5.0)
        vector.append(((rolloffSum / n) - 0.55) * 4.0)
        vector.append((lowHighRatioSum / n) * 1.8)

        let normalized = l2Normalize(vector)

        var medianPitch: Float? = nil
        if pitchEstimates.count >= 4 {
            let sorted = pitchEstimates.sorted()
            medianPitch = sorted[sorted.count / 2]
        }

        return VoicePrint(
            timbreVector: normalized,
            medianPitchHz: medianPitch,
            voicedFrameCount: voicedCount
        )
    }

    private func estimateFramePitch(audio: [Float], offset: Int, length: Int) -> Float? {
        // Lag 48 (~333 Hz) to lag 220 (~72.7 Hz) covers human adult speaking F0 cleanly
        let minLag = 48
        let maxLag = min(220, length / 2)
        guard maxLag > minLag else { return nil }

        // Compute zero-lag energy
        var energy0: Float = 0
        for i in 0..<(length - maxLag) {
            let s = audio[offset + i]
            energy0 += s * s
        }
        guard energy0 > 1e-5 else { return nil }

        var bestLag = 0
        var bestCorr: Float = 0

        for lag in minLag...maxLag {
            var corr: Float = 0
            var energyLag: Float = 0
            let limit = length - maxLag
            for i in 0..<limit {
                let a = audio[offset + i]
                let b = audio[offset + i + lag]
                corr += a * b
                energyLag += b * b
            }
            let norm = sqrt(energy0 * max(1e-9, energyLag))
            let r = corr / norm
            if r > bestCorr {
                bestCorr = r
                bestLag = lag
            }
        }

        guard bestCorr >= 0.42, bestLag > 0 else { return nil }
        return Float(sampleRate) / Float(bestLag)
    }

    // MARK: - Math Helpers

    private func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return max(-1, min(1, dot))
    }

    private func l2Normalize(_ v: [Float]) -> [Float] {
        var sqSum: Float = 0
        vDSP_dotpr(v, 1, v, 1, &sqSum, vDSP_Length(v.count))
        let norm = sqrt(max(1e-12, sqSum))
        var result = [Float](repeating: 0, count: v.count)
        var divisor = norm
        vDSP_vsdiv(v, 1, &divisor, &result, 1, vDSP_Length(v.count))
        return result
    }

    private func blendAndNormalize(old: [Float], new: [Float], alpha: Float) -> [Float] {
        guard old.count == new.count else { return new }
        var blended = [Float](repeating: 0, count: old.count)
        for i in 0..<old.count {
            blended[i] = old[i] * (1 - alpha) + new[i] * alpha
        }
        return l2Normalize(blended)
    }

    private static func hzToMel(_ hz: Float) -> Float {
        2595.0 * log10(1.0 + hz / 700.0)
    }

    private static func melToHz(_ mel: Float) -> Float {
        700.0 * (pow(10.0, mel / 2595.0) - 1.0)
    }

    private static func buildMelFilterbank(
        sampleRate: Double,
        fftSize: Int,
        numBands: Int,
        minFreq: Float,
        maxFreq: Float
    ) -> [[Float]] {
        let halfFFT = fftSize / 2
        let minMel = hzToMel(minFreq)
        let maxMel = hzToMel(maxFreq)

        var melPoints = [Float](repeating: 0, count: numBands + 2)
        for i in 0..<(numBands + 2) {
            melPoints[i] = minMel + Float(i) * (maxMel - minMel) / Float(numBands + 1)
        }
        let hzPoints = melPoints.map(melToHz)
        let binPoints = hzPoints.map { Int(floor(Float(fftSize + 1) * $0 / Float(sampleRate))) }

        var bank = [[Float]](repeating: [Float](repeating: 0, count: halfFFT), count: numBands)
        for m in 1...numBands {
            let left = binPoints[m - 1]
            let center = binPoints[m]
            let right = binPoints[m + 1]

            if center > left {
                for k in max(0, left)..<min(halfFFT, center) {
                    bank[m - 1][k] = Float(k - left) / Float(center - left)
                }
            }
            if right > center {
                for k in max(0, center)..<min(halfFFT, right) {
                    bank[m - 1][k] = Float(right - k) / Float(right - center)
                }
            }
        }
        return bank
    }

    private static func buildDCTMatrix(numBands: Int, numCoeffs: Int) -> [[Float]] {
        let scale = sqrt(2.0 / Float(numBands))
        var mat = [[Float]](repeating: [Float](repeating: 0, count: numBands), count: numCoeffs)
        for c in 1...numCoeffs {
            for b in 0..<numBands {
                mat[c - 1][b] = scale * cos(Float.pi * Float(c) * (Float(b) + 0.5) / Float(numBands))
            }
        }
        return mat
    }
}
