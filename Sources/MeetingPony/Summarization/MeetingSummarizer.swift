import Foundation
import FoundationModels
import NaturalLanguage

// MARK: - Decodable Structured Output DTOs

private struct GeneratedMeetingDTO: Decodable {
    var title: String
    var overview: String
    var keyDecisions: [String]
    var keyTopics: [String]
    var actionItems: [GeneratedActionItemDTO]
    var openQuestions: [String]
}

private struct GeneratedActionItemDTO: Decodable {
    var task: String
    var assignee: String
    var dueDate: String
    var priority: String
}

// MARK: - Meeting Summarizer

/// Generates structured post-meeting summaries and action items using macOS 26 Apple Intelligence
/// on-device `FoundationModels` (`SystemLanguageModel`) with grammar-constrained `DynamicGenerationSchema`,
/// plus an automatic local NLP fallback when Apple Intelligence is unavailable.
final class MeetingSummarizer {

    var isAppleIntelligenceAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability {
            return true
        }
        return false
    }

    func summarize(meeting: MeetingRecord) async -> MeetingSummary {
        let transcriptText = meeting.formattedTranscriptText()
        guard !transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return MeetingSummary(
                suggestedTitle: meeting.title,
                overview: "No speech was captured in this meeting.",
                keyDecisions: [],
                keyTopics: [],
                actionItems: [],
                openQuestions: [],
                engineName: "None"
            )
        }

        if isAppleIntelligenceAvailable {
            do {
                return try await summarizeWithAppleIntelligence(
                    transcript: transcriptText,
                    speakers: meeting.speakers.map(\.label)
                )
            } catch {
                return summarizeWithLocalNLP(meeting: meeting, fallbackReason: error.localizedDescription)
            }
        }

        return summarizeWithLocalNLP(meeting: meeting, fallbackReason: nil)
    }

    // MARK: - Apple Intelligence (FoundationModels + DynamicGenerationSchema)

    private func buildGenerationSchema() throws -> GenerationSchema {
        let stringSchema = DynamicGenerationSchema(type: String.self)
        let stringArraySchema = DynamicGenerationSchema(arrayOf: stringSchema, maximumElements: 6)

        let actionItemSchema = DynamicGenerationSchema(
            name: "ActionItem",
            description: "A single concrete action item assigned during the meeting.",
            properties: [
                DynamicGenerationSchema.Property(
                    name: "task",
                    description: "Specific actionable task starting with a verb.",
                    schema: stringSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "assignee",
                    description: "Speaker label or person responsible for the task.",
                    schema: stringSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "dueDate",
                    description: "Deadline or timeframe mentioned (e.g. Wednesday afternoon, Friday 2 PM), or empty string.",
                    schema: stringSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "priority",
                    description: "Priority level.",
                    schema: DynamicGenerationSchema(name: "Priority", anyOf: ["High", "Medium", "Low"])
                )
            ]
        )

        let rootSchema = DynamicGenerationSchema(
            name: "MeetingSummary",
            description: "Structured summary of a conference call transcript.",
            properties: [
                DynamicGenerationSchema.Property(
                    name: "title",
                    description: "Short meeting title in 3 to 7 words.",
                    schema: stringSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "overview",
                    description: "Concise 2 to 4 sentence executive summary of the meeting.",
                    schema: stringSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "keyDecisions",
                    description: "Key decisions or agreements reached during the call.",
                    schema: stringArraySchema
                ),
                DynamicGenerationSchema.Property(
                    name: "keyTopics",
                    description: "Main topics discussed in the meeting.",
                    schema: stringArraySchema
                ),
                DynamicGenerationSchema.Property(
                    name: "actionItems",
                    description: "Every concrete commitment, follow-up, or task mentioned.",
                    schema: DynamicGenerationSchema(arrayOf: actionItemSchema, maximumElements: 10)
                ),
                DynamicGenerationSchema.Property(
                    name: "openQuestions",
                    description: "Open questions, blockers, or risks remaining.",
                    schema: stringArraySchema
                )
            ]
        )

        return try GenerationSchema(root: rootSchema, dependencies: [])
    }

    private func summarizeWithAppleIntelligence(
        transcript: String,
        speakers: [String]
    ) async throws -> MeetingSummary {
        let clippedTranscript: String
        if transcript.count > 10_000 {
            let head = String(transcript.prefix(4_500))
            let tail = String(transcript.suffix(5_000))
            clippedTranscript = head + "\n\n[... middle section truncated ...]\n\n" + tail
        } else {
            clippedTranscript = transcript
        }

        let schema = try buildGenerationSchema()
        let session = LanguageModelSession(
            instructions: """
            You are an expert executive meeting assistant. Analyze the speaker-labeled conference call transcript carefully.
            Extract accurate decisions and every concrete commitment or action item with the exact speaker or person who owns it and any mentioned deadline.
            Never invent facts that are not in the transcript. Never duplicate or repeat the same action item. Keep descriptions crisp and actionable.
            """
        )

        let speakerList = speakers.isEmpty ? "Unknown speakers" : speakers.joined(separator: ", ")
        let prompt = """
        Participants: \(speakerList)

        Transcript:
        \(clippedTranscript)

        Produce a structured summary, key decisions, main topics, all action items (with assignee, dueDate, priority), and open questions.
        """

        let response = try await session.respond(to: prompt, schema: schema)
        let jsonStr = response.content.jsonString
        let data = Data(jsonStr.utf8)
        let analysis = try JSONDecoder().decode(GeneratedMeetingDTO.self, from: data)

        var seenTasks = Set<String>()
        let items: [ActionItem] = analysis.actionItems.compactMap { raw in
            let cleanedTitle = raw.task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedTitle.isEmpty else { return nil }
            let dedupKey = cleanedTitle.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard seenTasks.insert(dedupKey).inserted else { return nil }
            let cleanedDue = raw.dueDate.trimmingCharacters(in: .whitespacesAndNewlines)
            let priority = ActionItemPriority(rawValue: raw.priority.capitalized)
                ?? (cleanedDue.isEmpty ? .medium : .high)
            return ActionItem(
                title: cleanedTitle,
                assignee: raw.assignee.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Unassigned"
                    : raw.assignee.trimmingCharacters(in: .whitespacesAndNewlines),
                dueDate: cleanedDue.isEmpty ? nil : cleanedDue,
                priority: priority,
                isCompleted: false
            )
        }

        let cleanTitle = analysis.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return MeetingSummary(
            suggestedTitle: cleanTitle.isEmpty ? "Meeting Summary" : cleanTitle,
            overview: analysis.overview.trimmingCharacters(in: .whitespacesAndNewlines),
            keyDecisions: analysis.keyDecisions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            keyTopics: analysis.keyTopics
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            actionItems: items,
            openQuestions: analysis.openQuestions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            generatedAt: Date(),
            engineName: "Apple Intelligence (On-Device)"
        )
    }

    // MARK: - Local Deterministic NLP Fallback (NaturalLanguage)

    func summarizeWithLocalNLP(meeting: MeetingRecord, fallbackReason: String?) -> MeetingSummary {
        var actionItems: [ActionItem] = []
        var decisions: [String] = []
        var questions: [String] = []
        var allSentences: [(speaker: String, sentence: String)] = []

        let actionPatterns = [
            "i will ", "i'll ", "i am going to ", "i'm going to ",
            "we need to ", "can someone ", "action item", "follow up",
            "i can take", "let me ", "make sure to ", "please send",
            "schedule ", "draft ", "deploy ", "finish ", "update "
        ]
        let decisionPatterns = [
            "decided to", "agreed to", "let's go with", "postpone",
            "we will ship", "ready to ship", "approved", "finalized", "lock in"
        ]
        let deadlineRegex = try? NSRegularExpression(
            pattern: #"\b(by\s+(?:today|tomorrow|monday|tuesday|wednesday|thursday|friday|saturday|sunday|end of day|eod|next week)(?:\s+(?:morning|afternoon|evening))?|for\s+(?:monday|tuesday|wednesday|thursday|friday)\s+at\s+[0-9a-zA-Z: ]+|today|tomorrow|this week|right after this call)\b"#,
            options: [.caseInsensitive]
        )

        for seg in meeting.segments {
            let speakerName = meeting.speaker(for: seg.speakerId)?.label ?? "Speaker"
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = seg.text
            tokenizer.enumerateTokens(in: seg.text.startIndex..<seg.text.endIndex) { range, _ in
                let sentence = String(seg.text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard sentence.count > 12 else { return true }
                allSentences.append((speakerName, sentence))

                let lower = sentence.lowercased()

                if lower.hasSuffix("?") {
                    questions.append("\(speakerName): \(sentence)")
                }

                if decisionPatterns.contains(where: { lower.contains($0) }) {
                    decisions.append(sentence)
                }

                if actionPatterns.contains(where: { lower.contains($0) }) {
                    var dueDate: String? = nil
                    if let regex = deadlineRegex {
                        let nsRange = NSRange(sentence.startIndex..<sentence.endIndex, in: sentence)
                        if let match = regex.firstMatch(in: sentence, range: nsRange),
                           let r = Range(match.range, in: sentence) {
                            dueDate = String(sentence[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    actionItems.append(
                        ActionItem(
                            title: sentence,
                            assignee: speakerName,
                            dueDate: dueDate,
                            priority: dueDate != nil ? .high : .medium
                        )
                    )
                }
                return true
            }
        }

        let overviewSentences = Array(allSentences.prefix(3)).map(\.sentence)
        let overview = overviewSentences.isEmpty
            ? "Transcribed \(meeting.segments.count) segments across \(meeting.speakers.count) speakers."
            : overviewSentences.joined(separator: " ")

        let engineLabel = fallbackReason == nil
            ? "Local NLP Summarizer"
            : "Local NLP Summarizer (Fallback)"

        return MeetingSummary(
            suggestedTitle: meeting.title == "New Meeting" ? "Team Sync Summary" : meeting.title,
            overview: overview,
            keyDecisions: Array(decisions.prefix(5)),
            keyTopics: ["Meeting Discussion"],
            actionItems: actionItems,
            openQuestions: Array(questions.prefix(4)),
            generatedAt: Date(),
            engineName: engineLabel
        )
    }
}
