import Foundation
import NaturalLanguage

/// All displayed claims point to stable transcript IDs. Owners reference speaker IDs so
/// correcting a label updates the entire meeting without rewriting the spoken words.
struct MeetingNote: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case point, decision, action, question, proposal }
    enum Status: String, Codable, Sendable { case active, answered, accepted, superseded, cancelled, completed, rejected }
    struct Change: Codable, Hashable, Sendable {
        let segmentID: UUID
        let sequence: Int
        let text: String
        let owner: UUID?
        let deadline: String?
        let status: Status
        /// The task after an explicit named assignment, with the subject kept
        /// separately so a later handoff cannot display two different owners.
        var assignedTask: String?
    }
    let id: String
    let kind: Kind
    let topic: Int
    let text: String
    let rank: Int
    var changes: [Change]
    var latest: Change { changes[changes.count - 1] }
    var sourceIDs: [UUID] {
        var seen = Set<UUID>()
        return changes.map(\.segmentID).filter { seen.insert($0).inserted }
    }
    var active: Bool { latest.status == .active }
    func owner(in meeting: MeetingRecord) -> String? {
        guard let id = latest.owner, let speaker = meeting.speaker(for: id), speaker.isUnidentified != true else { return nil }
        return speaker.label
    }
}

struct MeetingTopic: Identifiable, Codable, Hashable, Sendable {
    let id: Int
    var title: String
    var titleSource: UUID
    var keywords: [String]
    var lastTime: Double
    var titleRank: Int
}

/// An incremental projection of finalized speech. It is also a usable offline fallback
/// on Macs without Apple Intelligence. No chat history or partial captions enter it.
struct MeetingNotes: Codable, Hashable, Sendable {
    private(set) var topics: [MeetingTopic] = []
    private(set) var items: [MeetingNote] = []
    private(set) var processed = 0
    private(set) var lastID: UUID?
    private(set) var through: Double = 0
    private(set) var english = false
    private(set) var untranslatedNonEnglishCount: Int? = nil
    var skippedNonEnglishCount: Int { untranslatedNonEnglishCount ?? 0 }
    var currentTopic: MeetingTopic? { topics.last }

    /// A damaged or obsolete derived cache must never prevent a recording
    /// from opening, or point a note at a missing transcript line.
    func isValid(for segments: [TranscriptSegment]) -> Bool {
        guard processed > 0, processed <= segments.count, segments[processed - 1].id == lastID else { return false }
        let ids = Set(segments.prefix(processed).map(\.id))
        return topics.enumerated().allSatisfy { $0.offset == $0.element.id && ids.contains($0.element.titleSource) }
            && items.allSatisfy { item in
                !item.changes.isEmpty && topics.indices.contains(item.topic) &&
                    item.changes.allSatisfy { ids.contains($0.segmentID) }
            }
    }

    func active(_ kind: MeetingNote.Kind) -> [MeetingNote] {
        items.filter { $0.kind == kind && $0.active }
            .sorted { $0.latest.sequence < $1.latest.sequence }
    }

    /// Include the strongest evidence, with a preference for recent topics and concrete changes.
    func highlights(limit: Int, topic: Int? = nil) -> [MeetingNote] {
        let eligible = items.enumerated().filter { _, item in
            item.active && (topic == nil || item.topic == topic) && (item.kind == .point || item.kind == .proposal)
        }
        let sorted = eligible.sorted { lhs, rhs in
            let a = lhs.element, b = rhs.element
            let aScore = a.rank - (items.count - lhs.offset) / 8
            let bScore = b.rank - (items.count - rhs.offset) / 8
            return aScore == bScore ? lhs.offset > rhs.offset : aScore > bScore
        }
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.element.text.lowercased()).inserted }
            .prefix(limit).sorted { $0.offset < $1.offset }.map(\.element)
    }

    static func updating(_ previous: MeetingNotes?, from meeting: MeetingRecord, english: Bool) -> MeetingNotes {
        var notes = previous ?? MeetingNotes()
        if notes.english != english || notes.processed > meeting.segments.count ||
            (notes.processed > 0 && meeting.segments[notes.processed - 1].id != notes.lastID) {
            notes = MeetingNotes()
        }
        notes.english = english
        for segment in meeting.segments.dropFirst(notes.processed) {
            if Task.isCancelled { break }
            // An uncertain word can reverse a decision, change a date or suggest
            // a different owner. Keep the entire line in the review queue until
            // confirmed. It must not silently supersede a reliable earlier item.
            if !segment.needsReview {
                let body = segment.displayText(englishOnly: english)
                if meeting.needsEnglishTranslation(segment) {
                    notes.untranslatedNonEnglishCount = (notes.untranslatedNonEnglishCount ?? 0) + 1
                    // Do not apply English decision/task/cancellation rules to untranslated
                    // non-English text; keep sentences as neutral discussion points only.
                    for (i, text) in TranscriptText.sentences(body).enumerated() {
                        notes.observeUntranslated(text, index: i, segment: segment)
                    }
                } else {
                    // Legacy recordings can contain an entire monologue in one saved row.
                    let statements = TranscriptText.sentences(body).flatMap(NoteLanguage.statements)
                    for (i, text) in statements.enumerated() {
                        notes.observe(text, index: i, segment: segment, speakers: meeting.speakers)
                    }
                }
            }
            notes.processed += 1
            notes.lastID = segment.id
            notes.through = max(notes.through, segment.endTime)
        }
        return notes
    }

    private mutating func observeUntranslated(_ raw: String, index: Int, segment: TranscriptSegment) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 4 || text.count >= 16 else { return }
        let key = "\(segment.id.uuidString)-\(index)"
        let terms = TranscriptText.terms(text.lowercased())
        let rank = min(3, words.count / 6)
        let topic = updateTopic(text, segment: segment, terms: terms, rank: rank, continuation: false)
        let change = MeetingNote.Change(segmentID: segment.id, sequence: processed, text: text,
                                        owner: nil, deadline: nil, status: .active, assignedTask: nil)
        items.append(MeetingNote(id: key, kind: .point, topic: topic, text: text, rank: rank, changes: [change]))
    }

    private mutating func observe(_ raw: String, index: Int, segment: TranscriptSegment, speakers: [SpeakerProfile]) {
        let text = TranscriptText.trimLeadIn(raw)
        let lower = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = lower.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return }
        let source = segment.id
        let speaker = speakers.first { $0.id == segment.speakerId }
        let owner = speaker?.isUnidentified == true ? nil : speaker?.id
        let key = "\(source.uuidString)-\(index)"
        let terms = TranscriptText.terms(lower)
        let deadline = NoteLanguage.deadline(text)
        let recent = segment.startTime - through < 45
        let question = lower.hasSuffix("?") || lower.hasSuffix("？")
        let nonTask = NoteLanguage.nonTaskIdiom.test(lower)
        let proposal = !nonTask && NoteLanguage.proposal.test(lower)
        let reported = NoteLanguage.reported.test(lower)
        let tentative = NoteLanguage.tentative.test(lower) || reported
        let decision = !question && !tentative && NoteLanguage.decision.test(lower)
        let revision = !question && !reported && NoteLanguage.revision.test(lower)
        let commitment = !question && !tentative && !decision && !nonTask && NoteLanguage.commitment.test(lower)
        let accepts = !question && !tentative && NoteLanguage.accepts.test(lower)
        let rejects = !question && !reported && NoteLanguage.rejects.test(lower)
        let answer = !question && !reported && NoteLanguage.answer.test(lower)
        let assignment = !question && !tentative && !decision && !nonTask && NoteLanguage.assignment.test(lower)
            ? NoteLanguage.assigneeMatch(text, speakers: speakers) : nil
        let assigned = assignment?.ownerID
        let hasAssignment = assignment != nil
        let cancel = !tentative && NoteLanguage.cancel.test(lower)
        let done = !tentative && NoteLanguage.done.test(lower)
        let reference = NoteLanguage.reference.test(lower)

        let sequence = processed
        func change(_ status: MeetingNote.Status, _ owner: UUID? = nil, _ due: String? = nil) -> MeetingNote.Change {
            .init(segmentID: source, sequence: sequence, text: text, owner: owner, deadline: due, status: status,
                  assignedTask: assignment?.task)
        }
        func related(_ kind: MeetingNote.Kind, allowRecent: Bool = false) -> Int? {
            // A correction may refer to an earlier task by name, or use "that" for the
            // most recent one. A new, unrelated action must not close its predecessor.
            var recentMatch: Int?
            for i in items.indices.reversed() {
                let item = items[i]
                guard item.active, item.kind == kind else { continue }
                let overlap = TranscriptText.terms(item.text).intersection(terms)
                if overlap.count >= 2 || (overlap.count == 1 && (revision || answer || rejects || decision || done || assigned != nil)) {
                    return i
                }
                if recentMatch == nil && allowRecent && recent && items.count - i <= 2 { recentMatch = i }
            }
            return recentMatch
        }
        func relatedActionForCancel() -> Int? {
            // Require at least 2 meaningful shared content words to cancel an open task,
            // OR same speaker + explicit anaphoric/task reference within a tight window.
            // Prevents unrelated sentences sharing a single topic word (e.g. "budget")
            // from cancelling an open task.
            let isAnaphoric = NoteLanguage.anaphoricCancel.test(lower)
            let namesTask = NoteLanguage.taskNoun.test(lower)
            var recentAnaphoricMatch: Int?
            for i in items.indices.reversed() {
                let item = items[i]
                guard item.active, item.kind == .action else { continue }
                let overlap = TranscriptText.terms(item.text).intersection(terms)
                if overlap.count >= 2 {
                    return i
                }
                let sameSpeaker = owner != nil && item.latest.owner == owner
                let tightWindow = recent && (items.count - i <= 2)
                if sameSpeaker && tightWindow {
                    if namesTask && overlap.count >= 1 {
                        return i
                    }
                    if recentAnaphoricMatch == nil && isAnaphoric {
                        recentAnaphoricMatch = i
                    }
                }
            }
            return recentAnaphoricMatch
        }

        var priorQuestion: Int?
        let shortDate = deadline != nil && words.count <= 4 && !question && !revision && !commitment
        if !question && !tentative && (answer || accepts || commitment || decision || hasAssignment || shortDate) {
            priorQuestion = related(.question, allowRecent: answer || accepts || shortDate)
            if shortDate, let i = priorQuestion, !NoteLanguage.dateQuestion.test(items[i].text.lowercased()) {
                priorQuestion = nil
            }
            if let i = priorQuestion {
                items[i].changes.append(change(.answered))
            }
        }
        var acceptedProposal: Int?
        let agreement = NoteLanguage.agreement.test(lower) && !tentative && !question
        if rejects || decision || agreement, priorQuestion == nil,
           let i = related(.proposal, allowRecent: rejects || agreement || reference) {
            items[i].changes.append(change(rejects ? .rejected : .accepted))
            if agreement && !rejects && !decision { acceptedProposal = i }
        }

        if !question && !tentative && NoteLanguage.withdrawal.test(lower),
           let i = related(.decision, allowRecent: reference || lower.hasPrefix("scratch")) {
            items[i].changes.append(change(.cancelled))
            return
        }
        if !question && !tentative && !decision && cancel,
           let i = relatedActionForCancel() {
            let old = items[i].latest
            items[i].changes.append(change(.cancelled, assigned ?? old.owner, deadline ?? old.deadline))
            return
        }
        if !question && !tentative && !decision && !cancel && (done || revision || commitment || assigned != nil),
           let i = related(.action, allowRecent: reference || lower == "done." || lower == "done") {
            let old = items[i].latest
            let sameOwner = old.owner == (assigned ?? owner)
            let takeOver = revision && NoteLanguage.takeOver.test(lower)
            let sameTask = TranscriptText.terms(items[i].text).intersection(terms).count >= 2
            if (done && (sameOwner || reference)) || (revision && (deadline != nil || assigned != nil || commitment || takeOver))
                || (sameTask && sameOwner && commitment) {
                let status: MeetingNote.Status = done ? .completed : .active
                items[i].changes.append(change(status, assigned ?? ((commitment || takeOver) ? owner : old.owner), deadline ?? old.deadline))
                return
            }
        }

        // "I'll take that" alone doesn't identify a task.
        if accepts && priorQuestion == nil && !revision { return }
        var kind = MeetingNote.Kind.point
        var actionOwner: UUID?
        var evidence: [MeetingNote.Change] = []
        var body = text
        if let i = acceptedProposal {
            kind = .decision
            body = items[i].text
            evidence = [items[i].changes[0]]
        } else if decision {
            kind = .decision
            if revision, let i = related(.decision, allowRecent: reference) {
                items[i].changes.append(change(.superseded))
            }
        } else if commitment || hasAssignment || (accepts && priorQuestion != nil) {
            kind = .action
            actionOwner = assigned ?? ((hasAssignment || NoteLanguage.collective.test(lower)) ? nil : owner)
            if accepts, let i = priorQuestion {
                let request = items[i]
                body = request.text
                evidence = [request.changes[0]]
            }
        } else if proposal {
            kind = .proposal
        } else if question {
            kind = .question
        } else if rejects || (answer && words.count < 4) {
            return
        } else if words.count < 4 && !text.contains(where: \.isNumber) && text.count < 16 {
            return
        }

        if kind == .point && (NoteLanguage.fragment.test(lower) || NoteLanguage.greeting.test(lower)) { return }
        var rank = min(3, words.count / 6)
        if NoteLanguage.explanation.test(lower) { rank += 5 }
        if reported { rank += NoteLanguage.negation.test(lower) ? 5 : 2 }
        if words.count > 26 { rank -= 3 }
        if words.count < 4 { rank -= 2 }
        if lower.contains(where: \.isNumber) { rank += 2 }
        if NoteLanguage.filler.test(lower) { rank -= 4 }
        if kind == .point && rank < 0 { return }
        let topic = updateTopic(text, segment: segment, terms: terms, rank: rank,
                                continuation: revision || accepts || answer)
        let due = deadline ?? (kind == .action && !evidence.isEmpty ? NoteLanguage.deadline(body) : nil)
        evidence.append(change(.active, actionOwner, kind == .action || kind == .question ? due : nil))
        items.append(MeetingNote(id: key, kind: kind, topic: topic, text: body, rank: rank, changes: evidence))
    }

    private mutating func updateTopic(_ text: String, segment: TranscriptSegment, terms: Set<String>, rank: Int,
                                      continuation: Bool) -> Int {
        let previous = topics.last
        let shift = NoteLanguage.shift.test(text.lowercased())
        let related = previous.map { !terms.isDisjoint(with: $0.keywords) } ?? false
        let gap = segment.startTime - (previous?.lastTime ?? 0)
        let changed = !continuation && (shift || gap > 60 ||
            (!related && terms.count >= 3 && (items.last?.topic == previous?.id) &&
             items.suffix(2).allSatisfy { $0.topic == previous?.id } && items.count >= 2))
        if topics.isEmpty || changed {
            let topic = MeetingTopic(id: topics.count, title: TranscriptText.title(text), titleSource: segment.id,
                                     keywords: terms.sorted(), lastTime: segment.endTime, titleRank: rank)
            topics.append(topic)
        } else {
            let i = topics.count - 1
            topics[i].lastTime = segment.endTime
            topics[i].keywords = Array((topics[i].keywords.filter { !terms.contains($0) } + terms.sorted()).suffix(48))
            if rank >= topics[i].titleRank + 2 && !continuation {
                topics[i].title = TranscriptText.title(text)
                topics[i].titleRank = rank
                topics[i].titleSource = segment.id
            }
        }
        return topics.count - 1
    }
}

private extension NSRegularExpression {
    func test(_ text: String) -> Bool { firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
}

/// These cues classify evidence; they never manufacture or rewrite a claim.
private enum NoteLanguage {
    // A single spoken sentence can contain two separately dated commitments.
    // Retain the original sentence as the citation for both clauses.
    static func statements(_ text: String) -> [String] {
        let lower = text.lowercased().replacingOccurrences(of: "’", with: "'")
        guard commitment.test(lower), !reported.test(lower), !tentative.test(lower),
              let join = text.range(of: #"(?i),?\s+and (?:then )?(?=(?:i(?: will|['’]ll) )|(?:run|send|share|finish|review|draft|publish|call|schedule|deploy|deliver|prepare|update|check|email)\b)"#, options: .regularExpression) else { return [text] }
        let first = String(text[..<join.lowerBound])
        let second = String(text[join.upperBound...])
        guard deadline(first) != nil && deadline(second) != nil else { return [text] }
        let subject = collective.test(lower) ? "We will " : "I will "
        return [first, commitment.test(second.lowercased()) ? second : subject + second]
    }

    static let dateQuestion = try! NSRegularExpression(pattern: #"\b(?:when|deadline|what (?:date|day|time)|which (?:day|date)|how soon)\b"#)
    static let takeOver = try! NSRegularExpression(pattern: #"\bi(?:'ll| will| can) take (?:over|it|that)\b"#)
    static let greeting = try! NSRegularExpression(pattern: #"^(?:thank(?:s| you) (?:everyone|for joining)|(?:good )?morning[!,]?(?: everyone)?[.!]*$|(?:hello|welcome) everyone[.!]*$)"#)
    static let negation = try! NSRegularExpression(pattern: #"\b(?:not|never|neither|no|denied|denies|n't)\b"#)
    static let assignment = try! NSRegularExpression(pattern: #"\b(?:will|is going to|are going to|agreed to|takes? over|owns?|needs? to)\b|'ll\b|,\s*please\b"#)
    static let reference = try! NSRegularExpression(pattern: #"\b(?:that|this|it|those|the deadline|the due date|the plan|never mind)\b"#)
    static let anaphoricCancel = try! NSRegularExpression(pattern: #"\b(?:(?:cancel|scrap|drop|skip|forget)\s+(?:that|this|it)|(?:that|this|it)(?:'s| is| was)?\s+(?:cancelled|canceled|scrapped|off)|never\s+mind|(?:don't|do not|no longer)\s+need\s+to(?:\s+do\s+(?:that|this|it))?|won't\s+be\s+(?:doing|sending)\s+(?:that|this|it))\b"#)
    static let taskNoun = try! NSRegularExpression(pattern: #"\b(?:task|action(?: item)?|todo|to-do|follow-up)\b"#)
    static let agreement = try! NSRegularExpression(pattern: #"^(?:yes|agreed|approved|let's do (?:it|that)|sounds good)[.!]*$"#)
    static let decision = try! NSRegularExpression(pattern: #"\b(?:we|i|the team|everyone|the group) (?:have |has |also |just |finally )*(?:decided|agreed|approved|chose|settled on|voted|confirmed|resolved)\b|^(?:decision|agreed (?:on|to)|approved (?:the|a)|final decision|we're going with)\b"#)
    static let tentative = try! NSRegularExpression(pattern: #"\b(?:maybe|perhaps|might|could|should|would|if|unless|suggest(?:ed|ion)?|propos(?:al|e|ed)|not sure|unsure|uncertain|unlikely|not convinced|hardly|probably|i think|we think|don't think|do not think|didn't think|doesn't think|don't believe|do not believe|didn't believe|doubt(?:ful|ed|ing)?|(?:haven't|have not|hasn't|has not|didn't|did not|never|not|not yet)\s+(?:really\s+)?(?:decided|decide|agreed|agree|approved|approve|chosen|chose|settled|settle|voted|vote|confirmed|confirm|resolved|resolve)|no (?:final )?(?:decision|agreement|approval|consensus)|nothing (?:was |has been |is )?(?:decided|agreed|approved|settled|confirmed|resolved)|(?:decided|agreed|approved|settled|confirmed|resolved)\s+(?:on\s+|to\s+)?(?:nothing|zero)|(?:don't|do not|didn't|did not|haven't|have not|never)\b[^.?!]*\b(?:decided|agreed|approved|settled|confirmed|resolved)\s+(?:on\s+|to\s+)?anything)\b"#)
    static let nonTaskIdiom = try! NSRegularExpression(pattern: #"(?:^|[,.!]\s+|^and |^then |^yes, |^okay, )(?:(?:i|we)(?:'ll| will| am going to| are going to)\s+(?:be\b|see\b|have to (?:see|think|wait|check back)\b|think about\b|wait and see\b)|let's see\b|we'll see\b|i'll see\b|have to see\b)|\b(?:be right back|will see\b|we'll see\b|let's see\b|i'll have to think\b|will have to (?:see|think)\b)\b"#)
    static let reported = try! NSRegularExpression(pattern: #"\b(?:said|reported|claimed|told|quoted|described|portrayed|says|according to)\b|[“”"]"#)
    static let commitment = try! NSRegularExpression(pattern: #"(?:^|[,.!]\s+|^and |^then |^yes, |^okay, )(?:i|we)(?:'ll| will| am going to| are going to| commit to| promise to| can take| can handle| can check| can send| can follow up)\b(?!\s+(?:not|never|be able to decide|need to discuss))|^(?:action item|todo|to-do|follow-up):"#)
    static let collective = try! NSRegularExpression(pattern: #"^(?:(?:yes|okay|no|and|actually)[, ]+)?(?:we\b|action item|todo|to-do|follow-up)"#)
    static let accepts = try! NSRegularExpression(pattern: #"^(?:(?:yes|sure|okay)[,. ]+)?(?:i(?:'ll| will| can) (?:take|do|handle) (?:it|that|this)|i've got (?:it|this)|on it)\b"#)
    static let proposal = try! NSRegularExpression(pattern: #"^(?:what if|how about|let's|i propose|i suggest|my proposal|could we|maybe we|we could|i think we should|we should consider)\b"#)
    static let rejects = try! NSRegularExpression(pattern: #"^(?:no(?:[,.!]|$)|rejected\b|let's not\b|we (?:rejected|shouldn't)|that's just a suggestion)"#)
    static let revision = try! NSRegularExpression(pattern: #"\b(?:instead|correction|actually|make (?:that|it)|moved? (?:it|that|the deadline)|change(?:d)? (?:it|the deadline)|new deadline|push(?:ed)? (?:it|that)|take over|reschedul\w*|reassign\w*)\b"#)
    static let withdrawal = try! NSRegularExpression(pattern: #"\b(?:withdraw|withdrew|withdrawn|revoked?|reversed?|rescind(?:ed)?|scratch) (?:that|the|our) decision\b"#)
    static let cancel = try! NSRegularExpression(pattern: #"\b(?:cancel(?:led|ed)?|scrap that|no longer (?:need|going to)|don't need to|won't be (?:doing|sending)|never mind)\b"#)
    static let done = try! NSRegularExpression(pattern: #"^(?:done\b|i(?:'ve| have)? (?:already )?(?:finished|completed|sent|delivered|submitted)\b|that(?:'s| is) done)"#)
    static let answer = try! NSRegularExpression(pattern: #"^(?:yes|no|sure|correct|right|absolutely|the answer is|it is|it's|that's right|it will be)\b"#)
    static let shift = try! NSRegularExpression(pattern: #"^(?:morning,? )?(?:moving on|next (?:topic|item|up)|switching (?:gears|topics)|on (?:the )?.+? side|turning to|as for|let's (?:talk about|discuss)|from .{2,28}, we)\b"#)
    static let explanation = try! NSRegularExpression(pattern: #"\b(?:because|therefore|as a response to|as a result|due to|but now|however|which means|the reason (?:is|was|for)|risk|blocked|problem|important|concern|impact)\b"#)
    static let filler = try! NSRegularExpression(pattern: #"^(?:then,? and |thank|good morning|hello|hi |welcome|let us quickly|yeah,|awesome|perfect|that is great)"#)
    static let fragment = try! NSRegularExpression(pattern: #"(?:\b(?:and|the|a|with|to|any|of|so|but|for|this|in)[.!…]*$|…$|^…)"#)
    static let due = try! NSRegularExpression(pattern: #"(?i)\b(?:(?:by|before|until|on|for|due|at|to)\s+)?(?:(?:next |this )?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|week|month)|today|tomorrow|tonight|(?:noon|midnight)(?: tomorrow| today)?|(?:right )?after (?:this|the) (?:meeting|call)|end of (?:the )?(?:day|week|month)|eod|cob|(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?) \d{1,2}(?:st|nd|rd|th)?|\d{1,4}[/-]\d{1,2}(?:[/-]\d{1,4})?|\d{1,2}(?::\d{2})?\s?(?:am|pm))(?: (?:morning|afternoon|evening|at (?:noon|\d{1,2}(?::\d{2})?(?:\s?[ap]m)?)))?\b"#)

    static func deadline(_ text: String) -> String? {
        guard let match = due.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return String(text[range])
    }

    struct AssignmentMatch {
        let ownerID: UUID?
        let task: String?
    }

    private static let nonPersonStarters = Set([
        "the", "this", "that", "these", "those", "it", "there", "here", "we", "they", "you", "he", "she",
        "someone", "somebody", "anyone", "anybody", "everyone", "everybody", "nobody", "nothing", "everything",
        "something", "what", "which", "who", "where", "when", "why", "how", "maybe", "perhaps", "actually",
        "however", "also", "then", "now", "still", "just", "only", "all", "both", "each", "some", "many",
        "most", "no", "not", "yes", "sure", "okay", "well", "first", "second", "next", "last", "today",
        "tomorrow", "yesterday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "team", "company", "system", "server", "app", "product", "design", "code",
        "budget", "project", "meeting", "call", "client", "customer", "release", "launch"
    ])

    private static let nonActionWillPrefix = try! NSRegularExpression(
        pattern: #"^(?:not|never|be|see|know|think|wait|hear|understand|feel|stay|have to (?:see|think|wait)|need to discuss)\b"#
    )
    private static let nonActionNeedsToPrefix = try! NSRegularExpression(
        pattern: #"^(?:not|never|be|see|know|think|wait|hear|understand|feel|stay|get|have|discuss|consider|decide)\b"#
    )
    private static let nonActionPleasePrefix = try! NSRegularExpression(
        pattern: #"^(?:wait|hold|note|see|be|listen|stop|excuse|pardon|don't|do not|never|let|know|remember|feel)\b"#
    )

    private static func isValidActionTail(_ tail: String, rejecting pattern: NSRegularExpression, minWords: Int = 1) -> Bool {
        let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,?!")))
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count >= minWords else { return false }
        let lower = trimmed.lowercased().replacingOccurrences(of: "’", with: "'")
        return !pattern.test(lower)
    }

    static func assigneeMatch(_ text: String, speakers: [SpeakerProfile]) -> AssignmentMatch? {
        // 1. Joint assignments: "Bob and Carol will...", "Bob and Carol are going to...", "Bob and Carol need to..."
        let jointPattern = #"^(?:(?:actually|correction|instead)[,: ]+)?([A-Z][\p{L}'’-]{1,24})\s+and\s+([A-Z][\p{L}'’-]{1,24})\s+(?:will|are going to|agreed to|need to)\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: jointPattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(match.range(at: 1), in: text),
           let r2 = Range(match.range(at: 2), in: text),
           let rTail = Range(match.range(at: 3), in: text) {
            let n1 = String(text[r1]).lowercased()
            let n2 = String(text[r2]).lowercased()
            let tail = String(text[rTail])
            if !nonPersonStarters.contains(n1) && !nonPersonStarters.contains(n2)
                && isValidActionTail(tail, rejecting: nonActionWillPrefix) {
                return AssignmentMatch(ownerID: nil, task: nil)
            }
        }

        // 2. Known identified speakers: "<Speaker> will / 'll / is going to / agreed to / takes over / owns / needs to / , please ..."
        let matches = speakers.compactMap { speaker -> AssignmentMatch? in
            guard speaker.isUnidentified != true else { return nil }
            let name = NSRegularExpression.escapedPattern(for: speaker.label)
            let directPattern = #"^(?:(?:actually|correction|instead)[,: ]+)?\#(name)(?: will|['’]ll| is going to| agreed to| takes? over| owns?)\s+(.+)$"#
            if let regex = try? NSRegularExpression(pattern: directPattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let rTail = Range(match.range(at: 1), in: text) {
                let tail = String(text[rTail]).trimmingCharacters(in: .whitespaces)
                if isValidActionTail(tail, rejecting: nonActionWillPrefix) {
                    return AssignmentMatch(ownerID: speaker.id, task: tail)
                }
            }
            let needsPattern = #"^(?:(?:actually|correction|instead)[,: ]+)?\#(name)\s+needs\s+to\s+(.+)$"#
            if let regex = try? NSRegularExpression(pattern: needsPattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let rTail = Range(match.range(at: 1), in: text) {
                let tail = String(text[rTail]).trimmingCharacters(in: .whitespaces)
                if isValidActionTail(tail, rejecting: nonActionNeedsToPrefix) {
                    return AssignmentMatch(ownerID: speaker.id, task: tail)
                }
            }
            let pleasePattern = #"^(?:(?:actually|correction|instead)[,: ]+)?\#(name),\s*please\s+(.+)$"#
            if let regex = try? NSRegularExpression(pattern: pleasePattern, options: .caseInsensitive),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let rTail = Range(match.range(at: 1), in: text) {
                let tail = String(text[rTail]).trimmingCharacters(in: .whitespaces)
                if isValidActionTail(tail, rejecting: nonActionPleasePrefix, minWords: 2) {
                    return AssignmentMatch(ownerID: speaker.id, task: tail)
                }
            }
            return nil
        }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 { return nil }

        // 3. External or unlinked named person: "Bob, please <action>" or "Bob needs to <action>"
        let namedPleasePattern = #"^([A-Z][\p{L}'’-]{1,24}),\s*please\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: namedPleasePattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let rName = Range(match.range(at: 1), in: text),
           let rTail = Range(match.range(at: 2), in: text) {
            let name = String(text[rName]).lowercased()
            let tail = String(text[rTail])
            if !nonPersonStarters.contains(name) && isValidActionTail(tail, rejecting: nonActionPleasePrefix, minWords: 2) {
                return AssignmentMatch(ownerID: nil, task: nil)
            }
        }

        let namedNeedsPattern = #"^([A-Z][\p{L}'’-]{1,24})\s+needs\s+to\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: namedNeedsPattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let rName = Range(match.range(at: 1), in: text),
           let rTail = Range(match.range(at: 2), in: text) {
            let name = String(text[rName]).lowercased()
            let tail = String(text[rTail])
            if !nonPersonStarters.contains(name) && isValidActionTail(tail, rejecting: nonActionNeedsToPrefix) {
                return AssignmentMatch(ownerID: nil, task: nil)
            }
        }

        return nil
    }
}

enum TranscriptText {
    /// One splitter per thread. Making one takes a system-wide lock, so a new one for every line
    /// made searching a large archive many times slower.
    private static var sentenceTokenizer: NLTokenizer {
        let key = "MeetingPony.sentenceTokenizer", storage = Thread.current.threadDictionary
        if let tokenizer = storage[key] as? NLTokenizer { return tokenizer }
        let tokenizer = NLTokenizer(unit: .sentence)
        storage[key] = tokenizer
        return tokenizer
    }

    static func sentences(_ text: String) -> [String] {
        let tokenizer = sentenceTokenizer
        tokenizer.string = text
        let ranges = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        return (ranges.isEmpty ? [text] : ranges.map { String(text[$0]) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static let stop = Set("""
        the and are but for not would yes sure now was she his our her can too who why you how any has its isn
        did don had does may then once were get all let will him this that have with their from your they them
        what when where about also been there going just said should could before after these those please
        instead tomorrow today next some take make we're i'll we'll that's let's again really still here into
        which other thanks good morning review friday monday tuesday wednesday thursday saturday sunday
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func trimLeadIn(_ text: String) -> String {
        // Remove discourse markers only. Preserve caveats like "apparently" or "I think".
        let body = text.replacingOccurrences(of: #"(?i)^(?:then, and |and |so |um, |uh, )(?=\p{L})"#,
                                            with: "", options: .regularExpression)
        guard body != text else { return text }
        return body.prefix(1).uppercased() + body.dropFirst()
    }

    static func terms(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 3 && !stop.contains($0) })
    }

    /// Prefer a noun phrase taken from the utterance itself over an invented heading.
    static func title(_ text: String) -> String {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        var phrases: [String] = [], current: [String] = []
        func flush() {
            if !current.isEmpty { phrases.append(current.joined(separator: " ")); current = [] }
        }
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace]) { tag, range in
            let word = String(text[range])
            if (tag == .noun || tag == .adjective || tag == .number) && !stop.contains(word.lowercased()) {
                current.append(word)
            } else { flush() }
            return true
        }
        flush()
        let best = phrases.filter { $0.count >= 3 }.max { $0.count < $1.count }
        let title = best ?? text.split(separator: " ").prefix(6).joined(separator: " ")
        if title.dropFirst().first?.isUppercase == true { return String(title.prefix(72)) }
        return String(title.prefix(1).uppercased() + title.dropFirst().prefix(71))
    }
}
