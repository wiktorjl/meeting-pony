import AVFoundation
import Foundation
import Speech

/// Only explicit replacements change recognized text. A spelling hint alone never
/// turns a similar-sounding word into a person's name or a project name.
struct MeetingVocabulary: Sendable {
    let hints: [String]
    private var replacements: [(String, String)] = []

    init(_ input: String, names: [String] = []) {
        var terms: [String] = []
        for line in input.components(separatedBy: .newlines).prefix(100) {
            let parts = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let term = parts.last, !term.isEmpty, term.count <= 100 else { continue }
            terms.append(term)
            if parts.count == 2 && !parts[0].isEmpty && parts[0].count <= 100 {
                replacements.append((parts[0], term))
            }
        }
        var seen = Set<String>()
        hints = (terms + names).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(150).map { String($0.prefix(100)) }
    }

    func correcting(_ text: String) -> String {
        replacements.reduce(text) { result, pair in
            let pattern = #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: pair.0) + #"(?![\p{L}\p{N}])"#
            return result.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: pair.1),
                                               options: [.regularExpression, .caseInsensitive])
        }
    }
}

/// A low-confidence sentence can be reviewed without blocking either capture stream.
/// The alternate is a suggestion. Only the user can replace the original transcript.
enum RecognitionReview {
    /// Ask the installed dictation pack for a suggestion. Never download a pack during a call.
    static func dictation(_ samples: [Float], localeID: String, hints: [String]) async throws -> String? {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else { return nil }
        let module = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                          reportingOptions: [], attributeOptions: [])
        guard await AssetInventory.status(forModules: [module]) == .installed,
              let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              format.sampleRate == 16_000, let audio = LiveTranscriber.makeAnalyzerBuffer(from16kFloat: samples, targetFormat: format)
        else { return nil }
        let analyzer = SpeechAnalyzer(modules: [module])
        await LiveTranscriber.configureContext(analyzer, hints: hints)
        let result = Task {
            var text = ""
            for try await part in module.results where part.isFinal { text += String(part.text.characters) }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        defer { result.cancel() }
        let stream = AsyncStream<AnalyzerInput> { input in
            input.yield(AnalyzerInput(buffer: audio))
            input.finish()
        }
        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await result.value
    }
}

extension LiveTranscriptionEvent {
    /// A primary result may contain several sentences, even within one speaker's turn.
    /// Split only at an actual timed token boundary, preserving every recognized character.
    func sentences(in piece: AttributedSpeech) -> [TranscriptSegment] {
        let timed = words.filter { $0.start >= piece.startTime - 0.001 && $0.start < piece.endTime - 0.001 }
        func make(_ text: String, _ tokens: [TimedWord], _ start: Double, _ end: Double) -> TranscriptSegment {
            let scores = tokens.compactMap(\.confidence)
            var segment = TranscriptSegment(speakerId: piece.speaker.id, text: text, startTime: start, endTime: end,
                                            confidence: scores.isEmpty ? confidence : scores.reduce(0,+) / Double(scores.count))
            let weak = tokens.filter { ($0.confidence ?? 1) < 0.55 && $0.text.contains { $0.isLetter || $0.isNumber } }
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !weak.isEmpty { segment.uncertainWords = weak }
            return segment
        }
        let joined = timed.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !timed.isEmpty, joined == piece.text else {
            return [make(piece.text, timed, piece.startTime, piece.endTime)]
        }
        // Ask the sentence tokenizer about abbreviations, decimals and non-Latin
        // punctuation, then split only when its boundary has a real audio time.
        let sentences = TranscriptText.sentences(joined)
        var boundaries = Set<Int>(), length = 0
        for sentence in sentences {
            length += sentence.lazy.filter { !$0.isWhitespace }.count
            boundaries.insert(length)
        }
        var start = 0, offset = 0, result: [TranscriptSegment] = []
        for i in timed.indices {
            offset += timed[i].text.lazy.filter { !$0.isWhitespace }.count
            guard i == timed.count - 1 || boundaries.contains(offset) else { continue }
            let slice = Array(timed[start...i])
            let body = slice.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { result.append(make(body, slice, timed[start].start, timed[i].end)) }
            start = i + 1
        }
        return result
    }
}
