import Foundation

/// Compare the *audio* intervals, never the order in which results arrived. The
/// two recognizers can put punctuation and window boundaries in different places.
struct PlaybackPhrase {
    let start: Double
    let end: Double
    let words: [String]
    let speakerId: UUID?

    init(_ text: String, from start: Double, to end: Double, speakerId: UUID? = nil) {
        self.start = start
        self.end = end
        self.speakerId = speakerId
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
        self.init(segment.text, from: segment.startTime, to: segment.endTime, speakerId: segment.speakerId)
    }

    static let timingSlack: Double = 0.25

    private static let negatives: Set<String> = [
        "not", "no", "never", "neither", "cannot", "disagree", "isnt", "dont", "arent", "wont",
        "wasnt", "cant", "shouldnt", "didnt", "couldnt", "wouldnt", "doesnt", "havent", "hasnt"
    ]
    private static let protected: Set<String> = negatives.union([
        "yes", "today", "tomorrow", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"
    ])
    private static let backchannels: Set<String> = [
        "yes", "yeah", "yep", "yup", "no", "nope", "nah", "right", "ok", "okay", "sure", "true",
        "agreed", "agree", "exactly", "correct", "thanks", "thank", "hello", "hi", "hey", "bye",
        "goodbye", "wait", "sorry", "really", "good", "nice", "great", "cool", "fine", "gotcha",
        "done", "uh", "um", "hmm", "mm", "mmhmm", "uhhuh"
    ]

    static func isBackchannel(_ word: String) -> Bool {
        backchannels.contains(word)
    }

    enum Match { case none, needsContext, strong }

    /// Merge adjacent words whose concatenation appears as a single word in `target`
    /// (e.g. "Chat GPT" vs "ChatGPT"), keeping the parallel phrase-index spans aligned.
    private static func fuseCompounds(_ tokens: [String], owners: [(lo: Int, hi: Int)],
                                      matching target: Set<String>) -> ([String], [(lo: Int, hi: Int)]) {
        var outWords: [String] = []
        var outOwners: [(lo: Int, hi: Int)] = []
        outWords.reserveCapacity(tokens.count)
        outOwners.reserveCapacity(owners.count)
        var i = 0
        while i < tokens.count {
            if i + 1 < tokens.count {
                let combined = tokens[i] + tokens[i + 1]
                if target.contains(combined) {
                    outWords.append(combined)
                    if !owners.isEmpty { outOwners.append((owners[i].lo, owners[i + 1].hi)) }
                    i += 2
                    continue
                }
            }
            outWords.append(tokens[i])
            if !owners.isEmpty { outOwners.append(owners[i]) }
            i += 1
        }
        return (outWords, outOwners)
    }

    private static func coveredDuration(of start: Double, to end: Double, by phrases: ArraySlice<PlaybackPhrase>, slack: Double) -> Double {
        var coverage = 0.0
        var coveredThrough = start
        for phrase in phrases {
            let lo = phrase.start - slack
            let hi = phrase.end + slack
            guard hi > coveredThrough else { continue }
            let until = min(hi, end)
            coverage += max(0, until - max(lo, coveredThrough))
            coveredThrough = max(coveredThrough, until)
        }
        return coverage
    }

    /// Align a mic phrase to a substring of the concurrently playing words.
    /// No bag-of-words or speaker-name matching. A standalone "yes" needs
    /// independent evidence, and a distinct mic clause must survive.
    func match(in playback: [PlaybackPhrase], preview: Bool = false) -> Match {
        guard !words.isEmpty, end > start else { return .none }
        let slack = Self.timingSlack
        let nearby = playback
            .filter { $0.end > start - slack && $0.start < end + slack && !$0.words.isEmpty }
            .sorted { $0.start < $1.start }
        guard !nearby.isEmpty else { return .none }

        var rawReference: [String] = []
        var rawOwners: [(lo: Int, hi: Int)] = []
        for (idx, phrase) in nearby.enumerated() {
            rawReference += phrase.words
            rawOwners += repeatElement((lo: idx, hi: idx), count: phrase.words.count)
        }

        // Normalize compound-word splits symmetrically ("Chat GPT" <-> "ChatGPT").
        let (localWords, _) = Self.fuseCompounds(words, owners: [], matching: Set(rawReference))
        let (reference, owners) = Self.fuseCompounds(rawReference, owners: rawOwners, matching: Set(localWords))

        // A preview may be a few words ahead on either input. Only the
        // provisional display may use a partial match.
        if preview, localWords.count >= 3, reference.count >= 3 {
            let coverage = Self.coveredDuration(of: start, to: end, by: nearby[...], slack: slack)
            if coverage >= (end - start) * 0.38 {
                let tail = min(5, min(localWords.count, reference.count))
                if localWords.suffix(tail).elementsEqual(reference.suffix(tail)) { return .strong }
            }
        }

        // Edit distance to the best contiguous portion of the reference. Free
        // prefixes and suffixes let one long sentence match several short ones.
        guard localWords.count <= 160, reference.count <= 480 else { return .none }
        var prev = Array(repeating: 0, count: reference.count + 1)
        var prevOrigin = Array(0...reference.count)
        var next = prev
        var nextOrigin = prevOrigin
        for (i, word) in localWords.enumerated() {
            next[0] = i + 1
            nextOrigin[0] = 0
            for j in reference.indices {
                let diag = prev[j] + (word == reference[j] ? 0 : 1)
                let diagOrigin = prevOrigin[j]
                let del = prev[j + 1] + 1
                let delOrigin = prevOrigin[j + 1]
                let ins = next[j] + 1
                let insOrigin = nextOrigin[j]
                // Among equal-cost alignments, prefer the earlier origin so an exact
                // prefix (e.g. "the animal didn't") is never traded for substitutions.
                var bestCost = diag
                var bestOrigin = diagOrigin
                if del < bestCost || (del == bestCost && delOrigin < bestOrigin) {
                    bestCost = del
                    bestOrigin = delOrigin
                }
                if ins < bestCost || (ins == bestCost && insOrigin < bestOrigin) {
                    bestCost = ins
                    bestOrigin = insOrigin
                }
                next[j + 1] = bestCost
                nextOrigin[j + 1] = bestOrigin
            }
            swap(&prev, &next)
            swap(&prevOrigin, &nextOrigin)
        }

        // Pick the minimum-error alignment, breaking ties toward the span with
        // the strongest time overlap and closest length to the mic phrase.
        let errors = prev.min() ?? localWords.count
        var bestRange: Range<Int>?
        var bestCoverage = -1.0
        var bestStrictCoverage = -1.0
        var bestSpanDiff = Int.max
        for col in 1...reference.count where prev[col] == errors {
            let lo = prevOrigin[col]
            guard lo < col else { continue }
            let firstPhrase = owners[lo].lo
            let lastPhrase = owners[col - 1].hi
            let slice = nearby[firstPhrase...lastPhrase]
            let cov = Self.coveredDuration(of: start, to: end, by: slice, slack: slack)
            let strict = Self.coveredDuration(of: start, to: end, by: slice, slack: 0)
            let spanDiff = abs((col - lo) - localWords.count)
            if strict > bestStrictCoverage
                || (strict == bestStrictCoverage && cov > bestCoverage)
                || (strict == bestStrictCoverage && cov == bestCoverage && spanDiff < bestSpanDiff) {
                bestStrictCoverage = strict
                bestCoverage = cov
                bestSpanDiff = spanDiff
                bestRange = lo..<col
            }
        }
        guard let matchedRange = bestRange else { return .none }
        let matchedReference = Array(reference[matchedRange])
        let minCoverage = (end - start) * (preview ? 0.38 : 0.60)
        if bestCoverage < minCoverage {
            // A trailing single-word echo can carry a slightly longer timestamp tail than
            // the digital line it echoes; require adjacent echo context before hiding it.
            if !preview, errors == 0, localWords.count == 1,
               !Self.protected.contains(localWords[0]), !Self.backchannels.contains(localWords[0]),
               bestStrictCoverage > 0 || bestCoverage >= 0.20 {
                return .needsContext
            }
            return .none
        }

        if errors == 0 {
            if localWords.count >= 4 || (preview && localWords.count >= 2) { return .strong }
            if localWords.count == 3,
               bestStrictCoverage >= (end - start) * 0.75,
               !localWords.contains(where: Self.protected.contains),
               !localWords.allSatisfy(Self.backchannels.contains) {
                return .strong
            }
            return .needsContext
        }
        // Do not treat a contradiction, a new number or a changed deadline as a
        // recognition variant of playback, even with many words in common.
        if localWords.count >= 4, abs(localWords.count - matchedReference.count) <= 2,
           localWords.contains(where: Self.negatives.contains) != matchedReference.contains(where: Self.negatives.contains) {
            return .none
        }
        if localWords.contains(where: { word in
            !matchedReference.contains(word) && (Self.protected.contains(word) || word.first?.isNumber == true)
        }) { return .none }
        if preview && localWords.count >= 4 && errors * 3 <= localWords.count { return .strong }
        // Very short slices can straddle two different sentence boundaries.
        // Only allow a small recognition difference with a nearby long match.
        if errors == 1 && (localWords.count == 3 || localWords.count == 4) &&
           localWords.filter(matchedReference.contains).count >= localWords.count - 1 {
            return .needsContext
        }
        if errors == 1 && localWords.count == 2 {
            let pairMatches: (String, String) -> Bool = { exact, fuzzy in
                matchedReference.contains(exact) && fuzzy.count >= 3 &&
                    matchedReference.contains(where: {
                        fuzzy.difference(from: $0).count == 1
                            || ($0.count >= fuzzy.count + 1 && $0.count <= fuzzy.count + 3
                                && ($0.hasSuffix(fuzzy) || $0.hasPrefix(fuzzy) || $0.hasSuffix(fuzzy + "e")))
                    })
            }
            if pairMatches(localWords[1], localWords[0]) || pairMatches(localWords[0], localWords[1]) {
                return .needsContext
            }
        }
        guard localWords.count >= 5, errors * 10 <= localWords.count * 3 else { return .none }
        // A microphone can pick up the call and then an independent local
        // comment. Do not drop a new ending just because the prefix matched.
        if !localWords.suffix(2).contains(where: matchedReference.contains) { return .none }
        if errors * 5 <= localWords.count { return .strong }
        // A long verbatim run (e.g. "$200" vs "two hundred dollars" followed by
        // the exact rest of the sentence) is unmistakably playback.
        var longestExact = 0
        var runLengths = Array(repeating: 0, count: matchedReference.count + 1)
        for word in localWords {
            var nextRun = Array(repeating: 0, count: matchedReference.count + 1)
            for j in matchedReference.indices where word == matchedReference[j] {
                let len = runLengths[j] + 1
                nextRun[j + 1] = len
                if len > longestExact { longestExact = len }
            }
            runLengths = nextRun
        }
        return longestExact >= 6 ? .strong : .needsContext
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
    mutating func hidePlaybackEchoes(near interval: ClosedRange<Double>? = nil,
                                     acousticMatches: Set<UUID> = []) -> Int? {
        guard microphoneEchoes?.restored != true else { return nil }
        let lo = (interval?.lowerBound ?? -.infinity) - 12
        let hi = (interval?.upperBound ?? .infinity) + 12
        var lower = segments.endIndex
        while lower > 0, segments[lower - 1].endTime >= lo { lower -= 1 }
        let region = segments[lower...].prefix { $0.startTime <= hi }
        guard region.contains(where: { $0.source == .localMicrophone && $0.reviewed != true }) else { return nil }
        let system = region.filter { $0.source == .remoteCall }.map(PlaybackPhrase.init)
        guard !system.isEmpty else { return nil }

        let slack = PlaybackPhrase.timingSlack
        // Advance with the transcript so opening a long saved recording doesn't
        // scan the entire system channel for each microphone sentence.
        var cursor = system.startIndex
        func nearbySystem(from start: Double, to end: Double) -> ArraySlice<PlaybackPhrase> {
            while cursor < system.endIndex && system[cursor].end <= start - slack { cursor += 1 }
            return system[cursor...].prefix { $0.start < end + slack }
        }

        var anchors: [TranscriptSegment] = []
        var uncertain: [TranscriptSegment] = []
        for line in region where line.source == .localMicrophone && line.reviewed != true {
            let nearby = nearbySystem(from: line.startTime, to: line.endTime)
            switch PlaybackPhrase(line).match(in: Array(nearby)) {
            case .strong:
                anchors.append(line)
            case .needsContext:
                if acousticMatches.contains(line.id) {
                    anchors.append(line)
                } else {
                    uncertain.append(line)
                }
            case .none:
                break
            }
        }

        // Consecutive same-speaker fragments split by stray punctuation (e.g. "can make fun."
        // + "Phone calls.") can form a strong playback match when scored together.
        if uncertain.count >= 2 {
            var promoted = Set<UUID>()
            var runStart = 0
            while runStart < uncertain.count {
                var runEnd = runStart
                while runEnd + 1 < uncertain.count,
                      uncertain[runEnd + 1].speakerId == uncertain[runStart].speakerId,
                      uncertain[runEnd + 1].startTime - uncertain[runEnd].endTime <= 0.65,
                      runEnd - runStart + 1 < 4 {
                    runEnd += 1
                }
                if runEnd > runStart {
                    let run = uncertain[runStart...runEnd]
                    let combinedText = run.map(\.text).joined(separator: " ")
                    let start = run.first!.startTime
                    let end = run.last!.endTime
                    let nearby = system.filter { $0.end > start - slack && $0.start < end + slack }
                    if PlaybackPhrase(combinedText, from: start, to: end).match(in: nearby) == .strong {
                        for line in run {
                            promoted.insert(line.id)
                            anchors.append(line)
                        }
                    }
                }
                runStart = runEnd + 1
            }
            if !promoted.isEmpty {
                uncertain.removeAll { promoted.contains($0.id) }
            }
        }

        func systemSpeakers(for line: TranscriptSegment) -> Set<UUID> {
            let strict = Set(system.compactMap { phrase -> UUID? in
                guard phrase.end > line.startTime && phrase.start < line.endTime else { return nil }
                return phrase.speakerId
            })
            if !strict.isEmpty { return strict }
            return Set(system.compactMap { phrase -> UUID? in
                guard phrase.end > line.startTime - slack && phrase.start < line.endTime + slack else { return nil }
                return phrase.speakerId
            })
        }

        let priorEchoes = (microphoneEchoes?.lines ?? []).filter { $0.endTime >= lo - 1 && $0.startTime <= hi + 1 }
        var known = (anchors + priorEchoes).sorted { $0.startTime < $1.startTime }
        var knownSpeakers: [UUID: Set<UUID>] = [:]
        for line in known { knownSpeakers[line.id] = systemSpeakers(for: line) }

        var short: [TranscriptSegment] = []
        var remaining = uncertain
        while !remaining.isEmpty && !known.isEmpty {
            var nextRemaining: [TranscriptSegment] = []
            var newlyMatched: [TranscriptSegment] = []
            for line in remaining {
                let words = PlaybackPhrase(line).words
                let isStandaloneBackchannel = words.count == 1 && PlaybackPhrase.isBackchannel(words[0])
                let lineSys = systemSpeakers(for: line)
                let matched = known.contains { anchor in
                    let gap = max(0, max(line.startTime - anchor.endTime, anchor.startTime - line.endTime))
                    guard gap <= 0.65 else { return false }
                    if anchor.speakerId == line.speakerId { return true }
                    guard !isStandaloneBackchannel, !lineSys.isEmpty,
                          let anchorSys = knownSpeakers[anchor.id], !anchorSys.isEmpty else { return false }
                    return lineSys.isDisjoint(with: anchorSys)
                }
                if matched {
                    newlyMatched.append(line)
                    short.append(line)
                    knownSpeakers[line.id] = lineSys
                } else {
                    nextRemaining.append(line)
                }
            }
            guard !newlyMatched.isEmpty else { break }
            known.append(contentsOf: newlyMatched)
            known.sort { $0.startTime < $1.startTime }
            remaining = nextRemaining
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
