import Foundation

/// Compare the *audio* intervals, never the order in which results arrived. The
/// two recognizers can put punctuation and window boundaries in different places.
struct PlaybackPhrase {
    let start: Double
    let end: Double
    let words: [String]

    init(_ text: String, from start: Double, to end: Double) {
        self.start = start
        self.end = end
        var tokens: [String] = []
        var token = ""
        for character in text.lowercased() where character != "'" && character != "’" {
            let alphanumeric = character.isLetter || character.isNumber
            if let last = token.last, !alphanumeric || last.isNumber != character.isNumber {
                tokens.append(token)
                token = ""
            }
            if alphanumeric { token.append(character) }
        }
        if !token.isEmpty { tokens.append(token) }
        words = tokens
    }

    init(_ event: LiveTranscriptionEvent) {
        self.init(event.text, from: event.startTime, to: event.endTime)
    }

    init(_ segment: TranscriptSegment) {
        self.init(segment.text, from: segment.startTime, to: segment.endTime)
    }

    private static let negatives: Set<String> = [
        "not", "no", "never", "neither", "cannot", "disagree", "isnt", "dont", "arent", "wont",
        "wasnt", "cant", "shouldnt", "didnt", "couldnt", "wouldnt", "doesnt", "havent", "hasnt"
    ]
    private static let protected: Set<String> = negatives.union([
        "yes", "today", "tomorrow", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"
    ])

    enum Match { case none, needsContext, strong }

    /// Align a mic phrase to a substring of the concurrently playing words.
    /// No bag-of-words or speaker-name matching. A standalone "yes" needs
    /// independent evidence, and a distinct mic clause must survive.
    func match(in playback: [PlaybackPhrase], preview: Bool = false) -> Match {
        guard !words.isEmpty, end > start else { return .none }
        let nearby = playback.filter { $0.end > start && $0.start < end && !$0.words.isEmpty }
        guard !nearby.isEmpty else { return .none }
        var coverage = 0.0
        var coveredThrough = start
        var reference: [String] = []
        for phrase in nearby {
            let until = min(phrase.end, end)
            coverage += max(0, until - max(phrase.start, coveredThrough))
            coveredThrough = max(coveredThrough, until)
            reference += phrase.words
        }
        guard coverage >= (end - start) * (preview ? 0.38 : 0.60) else { return .none }

        // A preview may be a few words ahead on either input. Only the
        // provisional display may use a partial match.
        if preview, words.count >= 3, reference.count >= 3 {
            let tail = min(5, min(words.count, reference.count))
            if words.suffix(tail).elementsEqual(reference.suffix(tail)) { return .strong }
        }

        // Edit distance to the best contiguous portion of the reference. Free
        // prefixes and suffixes let one long sentence match several short ones.
        guard words.count <= 160, reference.count <= 480 else { return .none }
        var prev = Array(repeating: 0, count: reference.count + 1)
        var next = prev
        for (i, word) in words.enumerated() {
            next[0] = i + 1
            for j in reference.indices {
                next[j + 1] = word == reference[j] ? prev[j] : min(prev[j], prev[j + 1], next[j]) + 1
            }
            swap(&prev, &next)
        }
        let errors = prev.min() ?? words.count
        if errors == 0 {
            return words.count >= 4 || (preview && words.count >= 2) ? .strong : .needsContext
        }
        // Do not treat a contradiction, a new number or a changed deadline as a
        // recognition variant of playback, even with many words in common.
        if words.count >= 4, abs(words.count - reference.count) <= 2,
           words.contains(where: Self.negatives.contains) != reference.contains(where: Self.negatives.contains) {
            return .none
        }
        if words.contains(where: { word in
            !reference.contains(word) && (Self.protected.contains(word) || word.first?.isNumber == true)
        }) { return .none }
        if preview && words.count >= 4 && errors * 3 <= words.count { return .strong }
        // Very short slices can straddle two different sentence boundaries.
        // Only allow a small recognition difference with a nearby long match.
        if errors == 1 && words.count == 3 && words.filter(reference.contains).count >= 2 {
            return .needsContext
        }
        if errors == 1 && words.count == 2, let last = words.last, reference.contains(last),
           words[0].count >= 3, reference.contains(where: { words[0].difference(from: $0).count == 1 }) {
            return .needsContext
        }
        guard words.count >= 5, errors * 10 <= words.count * 3 else { return .none }
        // A microphone can pick up the call and then an independent local
        // comment. Do not drop a new ending just because the prefix matched.
        if !words.suffix(2).contains(where: reference.contains) { return .none }
        return errors * 7 <= words.count ? .strong : .needsContext
    }
}

/// Short-lived evidence for the live captions. Finals are reconciled separately
/// after splitting into sentences. A preview can never discard a final result.
struct LivePlayback {
    private var recent: [PlaybackPhrase] = []
    private var preview: LiveTranscriptionEvent?
    private(set) var microphone: LiveTranscriptionEvent?
    private var lastMatchEnd: Double?

    mutating func system(_ event: LiveTranscriptionEvent) {
        if event.isFinal {
            recent.append(PlaybackPhrase(event))
            recent.removeAll { $0.end < event.endTime - 30 }
            if let preview, preview.utterance <= event.utterance { self.preview = nil }
        } else if event.utterance >= (preview?.utterance ?? 0) {
            preview = event.text.isEmpty ? nil : event
        }
    }

    mutating func local(_ event: LiveTranscriptionEvent) {
        guard event.utterance >= (microphone?.utterance ?? 0) else { return }
        microphone = event.isFinal || event.text.isEmpty ? nil : event
    }

    func waitingForSystem(at start: Double) -> Bool {
        max(preview?.endTime ?? 0, recent.last?.end ?? 0) <= start
    }

    mutating func overlapsPlayback(_ event: LiveTranscriptionEvent) -> Bool {
        var playback = recent
        if let preview { playback.append(PlaybackPhrase(preview)) }
        let local = PlaybackPhrase(event)
        switch local.match(in: playback, preview: true) {
        case .strong:
            lastMatchEnd = event.endTime
            return true
        case .needsContext:
            return lastMatchEnd.map { abs(event.startTime - $0) < 0.65 } ?? false
        case .none:
            return false
        }
    }

    mutating func pause() {
        preview = nil
        microphone = nil
        lastMatchEnd = nil
    }
}

/// Keep the original lines and their speaker references for reversible filtering.
/// Hidden copies are absent from the transcript, Notes, exports and speaker history.
struct MicrophoneEchoes: Codable, Hashable {
    var lines: [TranscriptSegment] = []
    var speakers: [SpeakerProfile] = []
    var restored = false
}

extension MeetingRecord {
    /// Evaluate just the affected neighborhood while recording. A late system
    /// result can explain a mic sentence already stored several seconds earlier.
    /// Returns the earliest changed index so live notes can replay that suffix.
    @discardableResult
    mutating func hidePlaybackEchoes(near interval: ClosedRange<Double>? = nil) -> Int? {
        guard microphoneEchoes?.restored != true else { return nil }
        let lo = (interval?.lowerBound ?? -.infinity) - 12
        let hi = (interval?.upperBound ?? .infinity) + 12
        var lower = segments.endIndex
        while lower > 0, segments[lower - 1].endTime >= lo { lower -= 1 }
        let region = segments[lower...].prefix { $0.startTime <= hi }
        guard region.contains(where: { $0.source == .localMicrophone && $0.reviewed != true }) else { return nil }
        let system = region.filter { $0.source == .remoteCall }.map(PlaybackPhrase.init)
        guard !system.isEmpty else { return nil }

        // Advance with the transcript so opening a long saved recording doesn't
        // scan the entire system channel for each microphone sentence.
        var cursor = system.startIndex
        var anchors: [TranscriptSegment] = []
        var uncertain: [TranscriptSegment] = []
        for line in region where line.source == .localMicrophone && line.reviewed != true {
            while cursor < system.endIndex && system[cursor].end <= line.startTime { cursor += 1 }
            let nearby = system[cursor...].prefix { $0.start < line.endTime }
            switch PlaybackPhrase(line).match(in: Array(nearby)) {
            case .strong: anchors.append(line)
            case .needsContext: uncertain.append(line)
            case .none: break
            }
        }
        let adjacent = (anchors + (microphoneEchoes?.lines.suffix(12) ?? [])).sorted { $0.startTime < $1.startTime }
        var next = adjacent.startIndex
        let short = uncertain.filter { line in
            while next < adjacent.endIndex && adjacent[next].endTime < line.startTime - 0.65 { next += 1 }
            return adjacent[next...].prefix { $0.startTime <= line.endTime + 0.65 }.contains { anchor in
                anchor.speakerId == line.speakerId &&
                min(abs(anchor.endTime - line.startTime), abs(anchor.startTime - line.endTime)) <= 0.65
            }
        }
        let ids = Set((anchors + short).map(\.id))
        guard !ids.isEmpty, let first = region.firstIndex(where: { ids.contains($0.id) }) else { return nil }
        let removed = region.filter { ids.contains($0.id) }
        var echoes = microphoneEchoes ?? MicrophoneEchoes()
        echoes.lines.append(contentsOf: removed)
        segments.removeAll { ids.contains($0.id) }
        let affected = Set(removed.map(\.speakerId))
        for id in affected {
            guard let i = speakers.firstIndex(where: { $0.id == id }) else { continue }
            let kept = segments.filter { $0.speakerId == id }
            if kept.isEmpty {
                let speaker = speakers.remove(at: i)
                if !echoes.speakers.contains(where: { $0.id == id }) { echoes.speakers.append(speaker) }
            } else {
                speakers[i].segmentCount = kept.count
                speakers[i].totalSpeakingSeconds = kept.reduce(0) { $0 + $1.duration }
            }
        }
        microphoneEchoes = echoes
        return first
    }

    mutating func restorePlaybackEchoes() {
        guard let echoes = microphoneEchoes, !echoes.lines.isEmpty else { return }
        for speaker in echoes.speakers where self.speaker(for: speaker.id) == nil { speakers.append(speaker) }
        segments.append(contentsOf: echoes.lines)
        segments.sort { $0.startTime < $1.startTime }
        microphoneEchoes = MicrophoneEchoes(restored: true)
    }
}
