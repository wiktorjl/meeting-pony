import Foundation

/// A reference is created by the app from a transcript ID, never from a generated URL.
struct NoteCitation: Codable, Hashable, Sendable {
    let line: Int
    let segmentID: UUID
    let time: String
}

struct NotesReport: Sendable {
    var lines: [String] = []
    var citations: [NoteCitation] = []
    var isAbstention: Bool = false
    var searchedLines: Int? = nil
    var totalLines: Int? = nil
    var text: String { lines.joined(separator: "\n") }

    mutating func append(_ text: String, sources: [TranscriptSegment] = []) {
        for source in sources {
            citations.append(NoteCitation(line: lines.count, segmentID: source.id, time: source.formattedTime))
        }
        lines.append(text.components(separatedBy: .newlines).joined(separator: " "))
    }

    /// One of the user's own notes. Its reference opens the note instead of a transcript line.
    mutating func append(note: UserNote) {
        citations.append(NoteCitation(line: lines.count, segmentID: note.id, time: note.formattedTime ?? "NOTE"))
        let time = note.formattedTime.map { "[\($0)] " } ?? ""
        lines.append("- \(time)My note — \(note.text.components(separatedBy: .newlines).joined(separator: " "))")
    }
}

enum NotesRequest: String, Sendable {
    case catchUp, decisions, actions, questions, notes, minutes, email, brief

    static func question(_ text: String) -> Self? {
        switch text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "catch me up on what has been discussed so far, especially the last few minutes.",
             "catch me up", "catch up", "what did i miss?": return .catchUp
        case "what decisions have been made so far?", "what were the key decisions made in this meeting?",
             "what did we decide?", "decisions", "decisions so far": return .decisions
        case "what action items, owners, or deadlines have come up so far?",
             "list every action item, who owns it, and any deadline mentioned.", "action items", "action items so far": return .actions
        case "what open questions or unresolved points have come up so far?",
             "what questions or issues were left unresolved?", "open questions": return .questions
        case "what are the top 3 takeaways from this meeting?": return .brief
        default: return nil
        }
    }

    static func template(_ prompt: String) -> Self? {
        SummaryTemplate.all.first { $0.systemPrompt == prompt }.flatMap { Self(rawValue: $0.id) }
    }
}

extension MeetingNote {
    /// Keep the request for a short acceptance, or the last complete task when
    /// only its date/owner changed. All original sentences stay in the timeline.
    var taskText: String {
        let administrative = #"(?i)^(?:(?:actually|yes|sure|okay|correction)[,: ]+)*(?:(?:i(?: will| can|['’]ll) |[\p{L} -]+ will )(?:take over|(?:take|do|handle) (?:it|that|this))|on it|i['’]ve got (?:it|this)|make (?:that|it)|(?:move|push|change|reschedule)(?:d)? (?:it|that|the deadline)|(?:the )?(?:new )?deadline)\b"#
        let detail = changes.reversed().first { change in
            change.text.range(of: administrative, options: .regularExpression) == nil
        } ?? changes[0]
        var body = detail.assignedTask ?? detail.text
        if let due = detail.deadline ?? latest.deadline, let range = body.range(of: due) {
            body.removeSubrange(range)
        }
        body = body.replacingOccurrences(
            of: #"(?i)^(?:(?:actually|yes|okay|sure|instead)[, ]+)*(?:(?:i|we)(?:['’]ll| will| am going to| are going to| can| promise to| commit to)|can (?:someone|you)|could (?:someone|you)|action item:|todo:|to-do:|follow-up:)\s+"#,
            with: "", options: .regularExpression)
        body = body.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,?!")))
        return body.isEmpty ? text : body.prefix(1).uppercased() + body.dropFirst()
    }

    var currentText: String {
        if kind == .decision && changes.count > 1 && active { return text + " — " + latest.text }
        guard kind == .action else { return text }
        return taskText + (latest.deadline.map { " · " + $0 } ?? "")
    }
}

extension MeetingRecord {
    var notesUseEnglish: Bool { translationTargetLanguage == "en" || hasTranslations }

    var isNonEnglishLanguage: Bool {
        guard let lang = languageIdentifier else { return false }
        return !SupportedSpeechLanguage.isEnglishLocale(lang)
    }

    var untranslatedNonEnglishSegmentCount: Int {
        segments.count(where: needsEnglishTranslation)
    }

    func report(_ template: SummaryTemplate) -> NotesReport? {
        NotesRequest(rawValue: template.id).map(report)
    }

    /// Fast paths operate on all confirmed items, independently of any model context window.
    func report(_ request: NotesRequest) -> NotesReport {
        let state = MeetingNotes.updating(liveNotes, from: self, english: notesUseEnglish)
        let byID = Dictionary(segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var report = NotesReport()
        let untranslated = untranslatedNonEnglishSegmentCount
        let langName = languageIdentifier.map { SupportedSpeechLanguage.shortDisplayName(for: $0) } ?? "non-English"
        var mentionedUntranslated = false

        func append(_ item: MeetingNote) {
            let evidence = item.sourceIDs.compactMap { byID[$0] }
            guard let last = evidence.last else { return }
            let who = item.kind == .action ? item.owner(in: self) ?? "Unassigned" : speaker(for: last.speakerId)?.label ?? "Speaker"
            let prefix = item.kind == .proposal ? "Proposed · " : ""
            // Times help inside the app, where each line links to its source. They'd be noise in an email.
            let time = request == .email ? "" : "[\(last.formattedTime)] "
            report.append("- \(time)\(prefix)\(who) — \(item.currentText)", sources: evidence)
        }

        func section(_ title: String, _ items: [MeetingNote], showEmpty: Bool = false) {
            if !items.isEmpty || showEmpty {
                report.append("## \(title)")
                if items.isEmpty {
                    if untranslated > 0 {
                        mentionedUntranslated = true
                        let noun = untranslated == 1 ? "line was" : "lines were"
                        report.append("Not checked — \(untranslated) untranslated \(langName) \(noun) not analyzed by English note rules. Translate to English to extract \(title.lowercased()).")
                    } else {
                        report.append("None identified.")
                    }
                }
                for item in items { append(item) }
            }
        }

        let decisions = state.active(.decision), actions = state.active(.action), questions = state.active(.question)
        let points = state.highlights(limit: 3)
        switch request {
        case .actions: section("Action items", actions, showEmpty: true)
        case .decisions: section("Decisions", decisions, showEmpty: true)
        case .questions: section("Open questions", questions, showEmpty: true)
        case .brief:
            let top = Array((decisions.suffix(1) + actions.suffix(1) + points.reversed()).prefix(3))
            section("Key takeaways", top, showEmpty: true)
        case .catchUp:
            let topic = state.currentTopic
            let latest = topic.map { state.highlights(limit: 3, topic: $0.id) } ?? []
            let discussion = latest.isEmpty ? points : latest
            section(latest.isEmpty ? "Recent discussion" : topic?.title ?? "Recent discussion", discussion)
            section("Decisions", Array(decisions.suffix(3)), showEmpty: true)
            section("Action items", Array(actions.suffix(3)), showEmpty: true)
            section("Open questions", Array(questions.suffix(2)))
        case .minutes, .notes, .email:
            if request == .email {
                report.append("Hi everyone,")
                report.append("Here are the highlights and next steps from our discussion.")
            }
            for topic in state.topics {
                section(topic.title, state.highlights(limit: request == .minutes ? 5 : 2, topic: topic.id))
            }
            section("Decisions", decisions, showEmpty: request != .email)
            section("Action items", actions, showEmpty: request != .email)
            section("Open questions", questions)
            // Personal notes stay out of the email, which goes to other people.
            if request != .email, !userNotes.isEmpty {
                report.append("## My notes")
                for note in userNotes { report.append(note: note) }
            }
            if request == .email { report.append("Thanks, everyone.") }
        }
        let pending = segments.filter(\.needsReview)
        if !pending.isEmpty, request != .email {
            let message = pending.count == 1 ? "1 sentence needs a wording check." : "\(pending.count) sentences need a wording check."
            report.append(message, sources: Array(pending.suffix(3)))
        }
        if untranslated > 0, !mentionedUntranslated, request != .email {
            let noun = untranslated == 1 ? "line was" : "lines were"
            report.append("\(untranslated) untranslated \(langName) \(noun) not checked by English note rules.")
        }
        if report.lines.isEmpty { report.append("No clear points yet.") }
        return report
    }
}
