import Foundation
import FoundationModels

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

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .emptyTranscript: return "There is no transcript to summarize yet."
        case .emptyPrompt: return "Enter a prompt describing how the transcript should be summarized."
        }
    }
}

/// Summarizes a transcript with on-device Apple Intelligence (`FoundationModels`), using a caller-supplied
/// system prompt. Long transcripts are condensed chunk-by-chunk first so they fit the model's context window.
final class MeetingSummarizer: Sendable {
    /// Character budget for transcript text in a single request (~2k tokens of the 4k context window,
    /// leaving room for instructions and the response).
    private let chunkCharacterLimit = 7_000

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
        onPartial: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        if let reason = Self.unavailableReason { throw SummarizerError.unavailable(reason) }
        let prompt = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw SummarizerError.emptyPrompt }
        var transcript = meeting.formattedTranscriptText()
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SummarizerError.emptyTranscript
        }

        // Condense long transcripts into notes until they fit in one request.
        var isCondensed = false
        while transcript.count > chunkCharacterLimit {
            await onPartial("Condensing a long transcript…")
            let condensed = try await condense(transcript)
            isCondensed = true
            guard condensed.count < transcript.count else {
                transcript = String(condensed.prefix(chunkCharacterLimit))
                break
            }
            transcript = condensed
        }

        let participants = meeting.speakers.map(\.label).joined(separator: ", ")
        let session = LanguageModelSession(instructions: prompt)
        let request = """
        Participants: \(participants.isEmpty ? "Unknown" : participants)

        \(isCondensed ? "Condensed notes of the meeting transcript" : "Transcript"):
        \(transcript)
        """

        var latest = ""
        for try await snapshot in session.streamResponse(to: request) {
            latest = snapshot.content
            await onPartial(latest)
        }
        return latest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits text into line-aligned chunks and rewrites each as dense notes.
    private func condense(_ text: String) async throws -> String {
        var chunks: [String] = []
        var current = ""
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if current.count + line.count + 1 > chunkCharacterLimit, !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            current += String(line.prefix(chunkCharacterLimit)) + "\n"
        }
        if !current.isEmpty { chunks.append(current) }

        var notes: [String] = []
        for chunk in chunks {
            let session = LanguageModelSession(instructions: """
            Condense this part of a meeting transcript into dense notes. Keep every fact, decision, commitment, \
            deadline, number, and question, and keep who said what using the speaker names. Use short bullet points.
            """)
            let response = try await session.respond(
                to: chunk,
                options: GenerationOptions(maximumResponseTokens: 600)
            )
            notes.append(response.content.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return notes.joined(separator: "\n")
    }
}
