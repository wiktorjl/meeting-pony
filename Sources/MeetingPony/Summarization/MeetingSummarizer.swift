import Foundation
import FoundationModels
import NaturalLanguage

// MARK: - Templates

struct SummaryTemplate: Identifiable, Hashable {
    let id: String
    let name: String
    let systemPrompt: String

    static let all: [SummaryTemplate] = [
        SummaryTemplate(
            id: "notes",
            name: "Meeting notes",
            systemPrompt: """
            You summarize meeting transcripts. Write:
            1. A 2–4 sentence overview.
            2. "## Decisions" — bullet list of decisions that were made.
            3. "## Action items" — bullet list in the form "Owner: task (deadline if mentioned)".
            4. "## Open questions" — bullet list, only if there are any.
            Only use facts stated in the transcript. Be concise.
            """
        ),
        SummaryTemplate(
            id: "actions",
            name: "Action items only",
            systemPrompt: """
            Extract every concrete action item, commitment, or follow-up from the meeting transcript.
            Output only a bullet list in the form "Owner: task (deadline if mentioned)".
            Use the speaker names from the transcript as owners. Do not repeat items. Do not invent anything.
            """
        ),
        SummaryTemplate(
            id: "brief",
            name: "Executive brief",
            systemPrompt: """
            Write an executive brief of this meeting for someone who did not attend.
            Output 3 to 5 short bullet points covering what was decided, what matters, and what happens next.
            Only use facts stated in the transcript.
            """
        ),
        SummaryTemplate(
            id: "minutes",
            name: "Detailed minutes",
            systemPrompt: """
            Write detailed meeting minutes. Group the discussion by topic, using a "## Topic" heading for each.
            Under each topic, use bullet points to capture who said what, decisions, and follow-ups, attributing points to speakers by name.
            Only use facts stated in the transcript.
            """
        ),
        SummaryTemplate(
            id: "email",
            name: "Follow-up email",
            systemPrompt: """
            Draft a short, friendly follow-up email to the meeting participants.
            Thank them, recap the key points and decisions in a few bullets, and list next steps with owners.
            Only use facts stated in the transcript. Output only the email body.
            """
        )
    ]

    static let `default` = all[0]
}

// MARK: - Summarizer

enum SummarizerError: LocalizedError {
    case unavailable(String)
    case emptyTranscript
    case emptyPrompt
    case unsupportedLanguage

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .emptyTranscript: return "There is no transcript to summarize yet."
        case .emptyPrompt: return "Enter a prompt describing how the transcript should be summarized."
        case .unsupportedLanguage:
            return "Apple Intelligence couldn't process this transcript's language (its on-device model doesn't support all languages, such as Polish). Try summarizing in English or check that your custom prompt is in a supported language."
        }
    }
}

/// Maps custom speaker names (which may trigger Apple Intelligence's language detector when repeated
/// on every turn) to neutral `Speaker N` placeholders and restores the original names in model output.
private struct SpeakerAliasMap: Sendable {
    private let realToAlias: [(real: String, alias: String)]
    private let aliasToReal: [(alias: String, real: String)]

    var isEmpty: Bool { realToAlias.isEmpty }

    init(speakers: [SpeakerProfile]) {
        let labels = Array(Set(speakers.map(\.label)))
        var usedNumbers = Set<Int>()
        for label in labels {
            if let num = Self.genericSpeakerNumber(label) {
                usedNumbers.insert(num)
            }
        }

        var nextNum = 1
        var pairs: [(real: String, alias: String)] = []
        for label in labels.sorted() {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed != "You",
                  Self.genericSpeakerNumber(trimmed) == nil else {
                continue
            }
            while usedNumbers.contains(nextNum) { nextNum += 1 }
            let alias = "Speaker \(nextNum)"
            usedNumbers.insert(nextNum)
            nextNum += 1
            pairs.append((real: label, alias: alias))
        }

        // Longest first so partial name matches don't shadow fuller names.
        self.realToAlias = pairs.sorted { $0.real.count > $1.real.count }
        self.aliasToReal = pairs
            .map { (alias: $0.alias, real: $0.real) }
            .sorted { $0.alias.count > $1.alias.count }
    }

    func apply(to text: String) -> String {
        guard !realToAlias.isEmpty else { return text }
        var result = text
        for pair in realToAlias {
            result = result.replacingOccurrences(of: pair.real, with: pair.alias)
        }
        return result
    }

    func restore(in text: String) -> String {
        guard !aliasToReal.isEmpty else { return text }
        var result = text
        for pair in aliasToReal {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: pair.alias) + "\\b"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: range,
                    withTemplate: NSRegularExpression.escapedTemplate(for: pair.real)
                )
            }
        }
        return result
    }

    private static func genericSpeakerNumber(_ label: String) -> Int? {
        guard label.hasPrefix("Speaker ") else { return nil }
        return Int(label.dropFirst("Speaker ".count))
    }
}

/// Summarizes a transcript with on-device Apple Intelligence (`FoundationModels`), using a caller-supplied
/// system prompt. Long transcripts are condensed chunk-by-chunk first so they fit the model's context window.
final class MeetingSummarizer: Sendable {
    /// Character budget for transcript text in a single request (~2k tokens of the 4k context window,
    /// leaving room for instructions and the response).
    private let chunkCharacterLimit = 7_000
    /// Character budget for Q&A transcript context (leaves extra room for question + recent Q&A + answer).
    private let qaCharacterLimit = 6_200

    private var model: SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Turn on Apple Intelligence in System Settings to generate summaries."
        case .unavailable(.modelNotReady):
            return "The Apple Intelligence model is still downloading. Try again in a few minutes."
        case .unavailable(.deviceNotEligible):
            return "This Mac doesn't support Apple Intelligence, which is needed for summaries."
        case .unavailable:
            return "Apple Intelligence is unavailable, so summaries can't be generated."
        }
    }

    /// Generates a summary, calling `onPartial` with the text produced so far as it streams in.
    func summarize(
        meeting: MeetingRecord,
        systemPrompt: String,
        preferEnglishTranslation: Bool = false,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        if let reason = Self.unavailableReason { throw SummarizerError.unavailable(reason) }
        let prompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw SummarizerError.emptyPrompt }
        let useEnglish = Self.shouldUseEnglishTranslations(for: meeting, requested: preferEnglishTranslation)
        var transcript = meeting.formattedTranscriptText(englishOnly: useEnglish)
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SummarizerError.emptyTranscript
        }

        let aliases = SpeakerAliasMap(speakers: meeting.speakers)
        var preferSanitized = false

        // Condense long transcripts into notes until they fit in one request.
        var isCondensed = false
        while transcript.count > chunkCharacterLimit {
            await onPartial("Condensing a long transcript…")
            let (condensed, usedSanitized) = try await condense(
                transcript,
                aliases: aliases,
                preferSanitized: preferSanitized
            )
            if usedSanitized { preferSanitized = true }
            isCondensed = true
            guard condensed.count < transcript.count else {
                transcript = String(condensed.prefix(chunkCharacterLimit))
                break
            }
            transcript = condensed
        }

        let participants = meeting.speakers.map(\.label).joined(separator: ", ")
        let sectionLabel = isCondensed ? "Condensed notes of the meeting transcript" : "Transcript"

        func buildRequest(transcriptBody: String, useAliases: Bool) -> String {
            let names = participants.isEmpty ? "Unknown" : (useAliases ? aliases.apply(to: participants) : participants)
            return """
            Participants: \(names)

            \(sectionLabel):
            \(transcriptBody)
            """
        }

        let sanitizedTranscript = Self.sanitizeForLanguageDetector(
            aliases.apply(to: transcript),
            level: .asciiFold
        )
        let candidates: [(body: String, useAliases: Bool)] = {
            var list: [(String, Bool)] = []
            if !preferSanitized {
                list.append((transcript, false))
            }
            list.append((sanitizedTranscript, true))
            let filteredModerate = Self.sanitizeForLanguageDetector(
                aliases.apply(to: transcript),
                level: .dropConfidentUnsupportedLines
            )
            if filteredModerate != sanitizedTranscript, !filteredModerate.isEmpty {
                list.append((filteredModerate, true))
            }
            let filteredStrict = Self.sanitizeForLanguageDetector(
                aliases.apply(to: transcript),
                level: .dropAnyUnsupportedLines
            )
            if filteredStrict != filteredModerate, !filteredStrict.isEmpty {
                list.append((filteredStrict, true))
            }
            return list
        }()

        var lastError: Error?
        for candidate in candidates {
            let request = buildRequest(transcriptBody: candidate.body, useAliases: candidate.useAliases)
            let session = LanguageModelSession(model: model, instructions: prompt)
            do {
                var latest = ""
                for try await snapshot in session.streamResponse(to: request) {
                    latest = candidate.useAliases ? aliases.restore(in: snapshot.content) : snapshot.content
                    await onPartial(latest)
                }
                return latest.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch where Self.isUnsupportedLanguageError(error) {
                lastError = error
                continue
            }
        }

        // Last resort for uncondensed transcripts: condense with bisection to isolate offending lines,
        // then summarize the condensed notes.
        if !isCondensed {
            await onPartial("Working around unsupported language fragments…")
            let (condensed, _, _) = try await condenseChunk(
                transcript,
                aliases: aliases,
                preferSanitized: true,
                depth: 0
            )
            if !condensed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let request = buildRequest(
                    transcriptBody: Self.sanitizeForLanguageDetector(aliases.apply(to: condensed), level: .asciiFold),
                    useAliases: true
                )
                let session = LanguageModelSession(model: model, instructions: prompt)
                do {
                    var latest = ""
                    for try await snapshot in session.streamResponse(to: request) {
                        latest = aliases.restore(in: snapshot.content)
                        await onPartial(latest)
                    }
                    return latest.trimmingCharacters(in: .whitespacesAndNewlines)
                } catch where Self.isUnsupportedLanguageError(error) {
                    lastError = error
                }
            }
        }

        if let lastError, Self.isUnsupportedLanguageError(lastError) {
            throw SummarizerError.unsupportedLanguage
        }
        throw lastError ?? SummarizerError.unsupportedLanguage
    }

    /// Splits text into balanced line-aligned chunks and rewrites each as dense notes.
    private func condense(
        _ text: String,
        aliases: SpeakerAliasMap,
        preferSanitized: Bool
    ) async throws -> (notes: String, usedSanitized: Bool) {
        let chunks = splitIntoBalancedChunks(text)
        var notes: [String] = []
        var usedSanitized = preferSanitized
        var hadUnsupportedError = false

        for chunk in chunks {
            let (chunkNotes, chunkSanitized, chunkFailedUnsupported) = try await condenseChunk(
                chunk,
                aliases: aliases,
                preferSanitized: usedSanitized,
                depth: 0
            )
            if chunkSanitized { usedSanitized = true }
            if chunkFailedUnsupported { hadUnsupportedError = true }
            if !chunkNotes.isEmpty {
                notes.append(chunkNotes)
            }
        }

        let joined = notes.joined(separator: "\n")
        if joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hadUnsupportedError {
            throw SummarizerError.unsupportedLanguage
        }
        return (joined, usedSanitized)
    }

    private func condenseChunk(
        _ chunk: String,
        aliases: SpeakerAliasMap,
        preferSanitized: Bool,
        depth: Int
    ) async throws -> (notes: String, usedSanitized: Bool, failedUnsupported: Bool) {
        let instructions = """
        Condense this part of a meeting transcript into dense notes. Keep every fact, decision, \
        commitment, deadline, number, and question, and keep who said what using the speaker names. Use short bullet points.
        """

        let aliased = aliases.apply(to: chunk)
        let folded = Self.sanitizeForLanguageDetector(aliased, level: .asciiFold)
        var candidates: [(text: String, useAliases: Bool)] = []
        if !preferSanitized {
            candidates.append((chunk, false))
        }
        candidates.append((folded, true))
        let filteredModerate = Self.sanitizeForLanguageDetector(aliased, level: .dropConfidentUnsupportedLines)
        if filteredModerate != folded, !filteredModerate.isEmpty {
            candidates.append((filteredModerate, true))
        }
        let filteredStrict = Self.sanitizeForLanguageDetector(aliased, level: .dropAnyUnsupportedLines)
        if filteredStrict != filteredModerate, !filteredStrict.isEmpty {
            candidates.append((filteredStrict, true))
        }

        for candidate in candidates {
            let framed = "Meeting transcript excerpt:\n\(candidate.text)"
            let session = LanguageModelSession(model: model, instructions: instructions)
            do {
                let response = try await session.respond(
                    to: framed,
                    options: GenerationOptions(maximumResponseTokens: 600)
                )
                let content = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let restored = candidate.useAliases ? aliases.restore(in: content) : content
                return (restored, candidate.useAliases, false)
            } catch where Self.isUnsupportedLanguageError(error) {
                continue
            }
        }

        // If a chunk still triggers unsupportedLanguageOrLocale, bisect it to isolate any bad lines
        // instead of failing the whole meeting.
        let lines = chunk.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if depth < 2 && lines.count >= 4 {
            let mid = lines.count / 2
            let left = lines[..<mid].joined(separator: "\n")
            let right = lines[mid...].joined(separator: "\n")
            let (lNotes, _, lFailed) = try await condenseChunk(left, aliases: aliases, preferSanitized: true, depth: depth + 1)
            let (rNotes, _, rFailed) = try await condenseChunk(right, aliases: aliases, preferSanitized: true, depth: depth + 1)
            let combined = [lNotes, rNotes].filter { !$0.isEmpty }.joined(separator: "\n")
            return (combined, true, lFailed && rFailed)
        }

        return ("", true, true)
    }

    private func splitIntoBalancedChunks(_ text: String) -> [String] {
        let total = text.count
        guard total > chunkCharacterLimit else { return [text] }
        let targetCount = max(1, (total + chunkCharacterLimit - 1) / chunkCharacterLimit)
        let softLimit = min(chunkCharacterLimit, (total + targetCount - 1) / targetCount)

        var chunks: [String] = []
        var current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let boundedLine = String(line.prefix(chunkCharacterLimit))
            let wouldExceedHard = current.count + boundedLine.count + 1 > chunkCharacterLimit
            let wouldExceedSoft = current.count + boundedLine.count + 1 > softLimit && chunks.count + 1 < targetCount
            if (wouldExceedHard || wouldExceedSoft), !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            current += boundedLine + "\n"
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    // MARK: - Live & Recorded Q&A

    /// Answers a question about a live or recorded meeting transcript, streaming partial tokens.
    /// For long meetings, retrieves the most relevant passages plus the latest turns in milliseconds
    /// so live Q&A stays responsive without re-condensing the entire transcript.
    func answerQuestion(
        meeting: MeetingRecord,
        liveCaptions: [VolatileCaption] = [],
        isLive: Bool = false,
        question: String,
        recentQA: [MeetingQAEntry] = [],
        preferEnglishTranslation: Bool = false,
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        if let reason = Self.unavailableReason { throw SummarizerError.unavailable(reason) }
        let cleanQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuestion.isEmpty else { throw SummarizerError.emptyPrompt }

        let useEnglish = Self.shouldUseEnglishTranslations(for: meeting, requested: preferEnglishTranslation)
        let initialBudget = qaCharacterLimit
        let (contextText, isExcerpt) = Self.selectQAContext(
            meeting: meeting,
            liveCaptions: liveCaptions,
            question: cleanQuestion,
            budget: initialBudget,
            useEnglishTranslations: useEnglish
        )
        guard !contextText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SummarizerError.emptyTranscript
        }

        do {
            return try await runQA(
                meeting: meeting,
                contextText: contextText,
                isExcerpt: isExcerpt,
                isLive: isLive,
                question: cleanQuestion,
                recentQA: recentQA,
                onPartial: onPartial
            )
        } catch where Self.isContextWindowError(error) {
            // Retry with a tighter character budget (e.g. dense token scripts or technical text).
            let (shorterText, shorterExcerpt) = Self.selectQAContext(
                meeting: meeting,
                liveCaptions: liveCaptions,
                question: cleanQuestion,
                budget: Int(Double(initialBudget) * 0.58),
                useEnglishTranslations: useEnglish
            )
            return try await runQA(
                meeting: meeting,
                contextText: shorterText,
                isExcerpt: shorterExcerpt,
                isLive: isLive,
                question: cleanQuestion,
                recentQA: Array(recentQA.suffix(1)),
                onPartial: onPartial
            )
        }
    }

    private func runQA(
        meeting: MeetingRecord,
        contextText: String,
        isExcerpt: Bool,
        isLive: Bool,
        question: String,
        recentQA: [MeetingQAEntry],
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let instructions = """
        You answer questions about a meeting transcript\(isLive ? " that is still being recorded live" : "").
        Rules:
        - Answer directly and concisely using ONLY facts stated in the transcript below.
        - Mention speaker names and timestamps like [04:12] when helpful.
        - If the transcript does not contain the answer yet, say so clearly — never guess or invent details.
        - Use brief Markdown bullets when listing multiple points.
        """

        let aliases = SpeakerAliasMap(speakers: meeting.speakers)
        let participants = meeting.speakers.map(\.label).joined(separator: ", ")
        let sectionHeader = isExcerpt
            ? "Relevant transcript excerpts and latest discussion"
            : (isLive ? "Live transcript so far" : "Transcript")

        let historyBlock: String = {
            let tail = Array(recentQA.suffix(2))
            guard !tail.isEmpty else { return "" }
            let rendered = tail.map { entry in
                let clippedAnswer = entry.answer.count > 320
                    ? String(entry.answer.prefix(320)) + "…"
                    : entry.answer
                return "Q: \(entry.question)\nA: \(clippedAnswer)"
            }.joined(separator: "\n\n")
            return "\nRecent Q&A:\n\(rendered)\n"
        }()

        func buildPrompt(transcriptBody: String, useAliases: Bool) -> String {
            let names = participants.isEmpty ? "Unknown" : (useAliases ? aliases.apply(to: participants) : participants)
            let qText = useAliases ? Self.foldToASCII(aliases.apply(to: question)) : question
            let hText = useAliases ? Self.foldToASCII(aliases.apply(to: historyBlock)) : historyBlock
            return """
            Meeting: \(useAliases ? Self.foldToASCII(meeting.title) : meeting.title)\(isLive ? " (Recording live)" : "")
            Participants: \(names)\(hText)
            \(sectionHeader):
            \(transcriptBody)

            Question: \(qText)
            """
        }

        let aliased = aliases.apply(to: contextText)
        let folded = Self.sanitizeForLanguageDetector(aliased, level: .asciiFold)
        var candidates: [(body: String, useAliases: Bool)] = [
            (contextText, false),
            (folded, true)
        ]
        let filteredModerate = Self.sanitizeForLanguageDetector(aliased, level: .dropConfidentUnsupportedLines)
        if filteredModerate != folded, !filteredModerate.isEmpty {
            candidates.append((filteredModerate, true))
        }
        let filteredStrict = Self.sanitizeForLanguageDetector(aliased, level: .dropAnyUnsupportedLines)
        if filteredStrict != filteredModerate, !filteredStrict.isEmpty {
            candidates.append((filteredStrict, true))
        }

        var lastError: Error?
        for candidate in candidates {
            let prompt = buildPrompt(transcriptBody: candidate.body, useAliases: candidate.useAliases)
            let session = LanguageModelSession(model: model, instructions: instructions)
            do {
                var latest = ""
                for try await snapshot in session.streamResponse(to: prompt) {
                    latest = candidate.useAliases ? aliases.restore(in: snapshot.content) : snapshot.content
                    await onPartial(latest)
                }
                return latest.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch where Self.isUnsupportedLanguageError(error) {
                lastError = error
                continue
            }
        }

        if let lastError, Self.isUnsupportedLanguageError(lastError) {
            throw SummarizerError.unsupportedLanguage
        }
        throw lastError ?? SummarizerError.unsupportedLanguage
    }

    private struct QALine {
        let speaker: String
        let formatted: String
        let text: String
        let isLiveCaption: Bool
    }

    private static let qaStopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "been", "being", "but", "by",
        "can", "could", "did", "do", "does", "doing", "done", "far", "for", "from",
        "get", "got", "had", "has", "have", "having", "he", "her", "here", "him",
        "his", "how", "i", "if", "in", "into", "is", "it", "its", "just", "me",
        "meeting", "more", "my", "no", "not", "now", "of", "on", "or", "our", "out",
        "please", "said", "say", "saying", "she", "should", "so", "some", "tell",
        "than", "that", "the", "their", "them", "then", "there", "these", "they",
        "this", "those", "to", "too", "up", "us", "very", "was", "we", "were",
        "what", "when", "where", "which", "who", "why", "will", "with", "would",
        "you", "your", "about", "anything", "catch", "happened", "summary", "summarize"
    ]

    private static func tokenizeForSearch(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !qaStopWords.contains($0) }
    }

    private static func shouldUseEnglishTranslations(for meeting: MeetingRecord, requested: Bool) -> Bool {
        guard meeting.hasTranslations else { return false }
        if requested { return true }
        // Automatically prefer English translations when Apple Intelligence doesn't natively support the meeting language (e.g. Polish).
        if let langID = meeting.languageIdentifier,
           let code = Locale(identifier: langID).language.languageCode?.identifier,
           !supportedLanguageCodes().contains(code) {
            return true
        }
        return false
    }

    /// Selects the full transcript when it fits in `budget`, or a chronological mix of the
    /// highest-relevance earlier turns + the full recent tail for long calls.
    private static func selectQAContext(
        meeting: MeetingRecord,
        liveCaptions: [VolatileCaption],
        question: String,
        budget: Int,
        useEnglishTranslations: Bool = false
    ) -> (text: String, isExcerpt: Bool) {
        var lines: [QALine] = meeting.segments.map { seg in
            let name = meeting.speaker(for: seg.speakerId)?.label ?? "Speaker"
            let body = seg.displayText(englishOnly: useEnglishTranslations)
            return QALine(
                speaker: name,
                formatted: "[\(seg.formattedTime)] \(name): \(body)",
                text: body,
                isLiveCaption: false
            )
        }
        for cap in liveCaptions.sorted(by: { $0.startTime < $1.startTime }) {
            let raw = (useEnglishTranslations ? (cap.translatedText ?? cap.text) : cap.text)
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            lines.append(QALine(
                speaker: cap.speakerLabel,
                formatted: "[Live] \(cap.speakerLabel): \(trimmed)",
                text: trimmed,
                isLiveCaption: true
            ))
        }
        guard !lines.isEmpty else { return ("", false) }

        let full = lines.map(\.formatted).joined(separator: "\n")
        if full.count <= budget {
            return (full, false)
        }

        // 1. Always reserve the recent tail (~42% of budget) so live/recent questions have fresh context.
        let tailBudget = max(1_200, Int(Double(budget) * 0.42))
        var selectedIndices = Set<Int>()
        var usedChars = 0

        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            let lineLen = lines[idx].formatted.count + 1
            if usedChars + lineLen > tailBudget && !selectedIndices.isEmpty {
                break
            }
            selectedIndices.insert(idx)
            usedChars += lineLen
        }

        let earliestTailIndex = selectedIndices.min() ?? lines.count
        let earlierRange = 0..<earliestTailIndex
        let remainingBudget = max(0, budget - usedChars - 120)

        if !earlierRange.isEmpty && remainingBudget > 200 {
            let queryTokens = Set(tokenizeForSearch(question))
            let questionLower = question.lowercased()

            // Document frequency across earlier segments for lightweight IDF weighting.
            var docFreq: [String: Int] = [:]
            let earlierTokens: [[String]] = earlierRange.map { idx in
                let toks = tokenizeForSearch(lines[idx].text)
                for t in Set(toks) { docFreq[t, default: 0] += 1 }
                return toks
            }

            let docCount = Double(max(1, earlierRange.count))
            var scored: [(index: Int, score: Double)] = []
            scored.reserveCapacity(earlierRange.count)

            for idx in earlierRange {
                let toks = earlierTokens[idx]
                var score = 0.0
                if !queryTokens.isEmpty {
                    let lineSet = Set(toks)
                    for q in queryTokens {
                        if lineSet.contains(q) {
                            let df = Double(docFreq[q] ?? 1)
                            score += log((docCount + 1.0) / (df + 1.0)) + 1.0
                        } else if q.count >= 4, lineSet.contains(where: { $0.hasPrefix(q) || q.hasPrefix($0) }) {
                            score += 0.65
                        }
                    }
                    score /= sqrt(Double(toks.count) + 4.0)
                }

                // Boost lines spoken by a speaker explicitly named in the question.
                let speakerLower = lines[idx].speaker.lowercased()
                let speakerParts = speakerLower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count >= 2 }
                if questionLower.contains(speakerLower) || speakerParts.contains(where: { queryTokens.contains($0) }) {
                    score += 2.2
                }

                if score > 0 {
                    scored.append((index: idx, score: score))
                }
            }

            var addedEarlierChars = 0
            if !scored.isEmpty {
                scored.sort { a, b in
                    if a.score != b.score { return a.score > b.score }
                    return a.index > b.index
                }

                for item in scored {
                    // Add the matched turn and, when room allows, its immediate neighbors for context.
                    let candidates = [item.index, item.index - 1, item.index + 1]
                    for c in candidates where earlierRange.contains(c) && !selectedIndices.contains(c) {
                        let cost = lines[c].formatted.count + 1
                        if addedEarlierChars + cost <= remainingBudget {
                            selectedIndices.insert(c)
                            addedEarlierChars += cost
                        }
                    }
                    if addedEarlierChars >= remainingBudget - 80 { break }
                }
            } else {
                // Broad catch-up question (no specific content keywords): sample evenly across earlier call.
                let strideStep = max(1, earlierRange.count / 18)
                var idx = 0
                while idx < earlierRange.count {
                    let cost = lines[idx].formatted.count + 1
                    if addedEarlierChars + cost <= remainingBudget {
                        selectedIndices.insert(idx)
                        addedEarlierChars += cost
                    }
                    idx += strideStep
                }
            }
        }

        let sorted = selectedIndices.sorted()
        var out: [String] = []
        var prev = -1
        for idx in sorted {
            if prev >= 0 && idx > prev + 1 {
                out.append("[… earlier lines omitted …]")
            } else if prev == -1 && idx > 0 {
                out.append("[… earlier lines omitted …]")
            }
            out.append(lines[idx].formatted)
            prev = idx
        }
        return (out.joined(separator: "\n"), true)
    }

    // MARK: - Language Detector Recovery

    private enum SanitizeLevel {
        case asciiFold
        case dropConfidentUnsupportedLines
        case dropAnyUnsupportedLines
    }

    private static func isUnsupportedLanguageError(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.unsupportedLanguageOrLocale = error {
            return true
        }
        return false
    }

    private static func isContextWindowError(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.exceededContextWindowSize = error {
            return true
        }
        return false
    }

    private static func supportedLanguageCodes() -> Set<String> {
        Set(SystemLanguageModel.default.supportedLanguages.compactMap { $0.languageCode?.identifier })
    }

    private static func foldToASCII(_ text: String) -> String {
        let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
        let stripped = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        return stripped
            .replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "Ł", with: "L")
            .replacingOccurrences(of: "đ", with: "d")
            .replacingOccurrences(of: "Đ", with: "D")
            .replacingOccurrences(of: "ø", with: "o")
            .replacingOccurrences(of: "Ø", with: "O")
    }

    private static func sanitizeForLanguageDetector(_ text: String, level: SanitizeLevel) -> String {
        let folded = foldToASCII(text)
        guard level != .asciiFold else { return folded }

        let supported = supportedLanguageCodes()
        let threshold: Double = (level == .dropConfidentUnsupportedLines) ? 0.50 : 0.0
        let recognizer = NLLanguageRecognizer()

        let kept = folded.components(separatedBy: "\n").filter { line in
            let body: String
            if let colon = line.range(of: ": ") {
                body = String(line[colon.upperBound...])
            } else {
                body = line
            }
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 12 else { return true }

            recognizer.reset()
            recognizer.processString(trimmed)
            let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
            guard let top = hypotheses.max(by: { $0.value < $1.value }) else { return true }
            let code = top.key.rawValue.split(separator: "-").first.map(String.init) ?? top.key.rawValue
            if !supported.contains(code), top.value >= threshold {
                return false
            }
            return true
        }

        let joined = kept.joined(separator: "\n")
        if level == .dropAnyUnsupportedLines {
            return String(joined.unicodeScalars.filter { $0.isASCII })
        }
        return joined
    }
}
