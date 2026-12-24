import Foundation
import FoundationModels
import Testing
@testable import MeetingPony

struct AIFixTests {
    let alex = SpeakerProfile(label: "Alex", colorHex: SpeakerProfile.palette[0])
    let sam = SpeakerProfile(label: "Sam", colorHex: SpeakerProfile.palette[1])
    let bob = SpeakerProfile(label: "Bob", colorHex: SpeakerProfile.palette[2])
    let carol = SpeakerProfile(label: "Carol", colorHex: SpeakerProfile.palette[3])

    private func recording(
        _ lines: [(SpeakerProfile, String)],
        speakers: [SpeakerProfile]? = nil,
        languageIdentifier: String? = nil
    ) -> MeetingRecord {
        let roster = speakers ?? [alex, sam, bob, carol]
        return MeetingRecord(
            speakers: roster,
            segments: lines.enumerated().map { index, row in
                TranscriptSegment(
                    speakerId: row.0.id,
                    text: row.1,
                    startTime: Double(index * 5),
                    endTime: Double(index * 5 + 4)
                )
            },
            languageIdentifier: languageIdentifier
        )
    }

    // MARK: - MeetingNotes Classifier Fixes (AI #4)

    @Test func unrelatedCancellationDoesNotDeleteOpenTask() throws {
        // Same speaker AND different speaker mentioning "cancelled" with only 1 overlapping word ("budget")
        for canceller in [alex, sam] {
            let meeting = recording([
                (alex, "I will send the budget report to finance by Friday."),
                (canceller, "The dinner was cancelled because the budget was tight.")
            ])
            let notes = MeetingNotes.updating(nil, from: meeting, english: false)
            let actions = notes.active(.action)
            #expect(actions.count == 1)
            #expect(actions.first?.currentText.localizedCaseInsensitiveContains("budget report") == true)
            #expect(actions.first?.owner(in: meeting) == "Alex")
        }

        // Same-speaker anaphoric cancellation within a tight window SHOULD still cancel.
        let anaphoric = recording([
            (alex, "I will send the budget report to finance by Friday."),
            (alex, "Actually, cancel that.")
        ])
        #expect(MeetingNotes.updating(nil, from: anaphoric, english: false).active(.action).isEmpty)

        // Two meaningful shared content words ("budget" + "report") SHOULD still cancel.
        let explicit = recording([
            (alex, "I will send the budget report to finance by Friday."),
            (sam, "Please cancel the budget report.")
        ])
        #expect(MeetingNotes.updating(nil, from: explicit, english: false).active(.action).isEmpty)

        // Unrelated passive sentence containing "it" must NOT falsely trigger anaphoric cancel.
        let passiveIt = recording([
            (alex, "I will send the budget report to finance by Friday."),
            (alex, "The dinner was cancelled because it was raining.")
        ])
        #expect(MeetingNotes.updating(nil, from: passiveIt, english: false).active(.action).count == 1)
    }

    @Test func negatedAndDoubtfulDecisionsAreRejected() {
        let meeting = recording([
            (alex, "I don't think we decided anything about pricing."),
            (sam, "I doubt we agreed to the discount."),
            (alex, "We approved nothing today."),
            (sam, "We haven't decided on the launch schedule."),
            (alex, "We didn't agree to that vendor contract."),
            (sam, "No decision on the enterprise tier yet."),
            (alex, "Nothing was decided about the logo."),
            (sam, "We decided to freeze schema changes until Monday.")
        ])
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let decisions = notes.active(.decision)
        #expect(decisions.count == 1)
        #expect(decisions.first?.text == "We decided to freeze schema changes until Monday.")
    }

    @Test func nonTaskIdiomsAreExcludedFromActionItems() {
        let meeting = recording([
            (alex, "I'll be right back."),
            (sam, "We will see how it goes."),
            (alex, "Let's see what happens tomorrow."),
            (sam, "We'll see."),
            (alex, "I will be out on Friday."),
            (sam, "We have to see about the venue."),
            (alex, "I'll have to think about that."),
            (sam, "I will publish the changelog by Thursday.")
        ])
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let actions = notes.active(.action)
        #expect(actions.count == 1)
        #expect(actions.first?.currentText.localizedCaseInsensitiveContains("changelog") == true)
        #expect(notes.active(.proposal).isEmpty)
    }

    @Test func capturesAdditionalTaskPhrasingsWithoutFalsePositives() {
        let meeting = recording([
            (alex, "Bob and Carol will prepare the launch slides by Thursday."),
            (alex, "Bob, please send the invoice to finance by Monday."),
            (alex, "Bob needs to review the security checklist before Friday."),
            // Non-action false positives that must NOT become tasks:
            (alex, "Bob needs to know the final launch date."),
            (alex, "Bob needs to be in the office tomorrow."),
            (alex, "Bob, please wait a second."),
            (alex, "Bob and Carol will be out tomorrow.")
        ])
        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        let actions = notes.active(.action)
        #expect(actions.count == 3)
        #expect(actions.contains { $0.text.contains("Bob and Carol will prepare the launch slides") })
        #expect(actions.contains { $0.currentText.localizedCaseInsensitiveContains("invoice") && $0.owner(in: meeting) == "Bob" })
        #expect(actions.contains { $0.currentText.localizedCaseInsensitiveContains("security checklist") && $0.owner(in: meeting) == "Bob" })

        // External names not yet in `meeting.speakers` should also be captured cleanly.
        let external = recording([
            (alex, "Bob and Carol will prepare the quarterly deck by Friday."),
            (alex, "Bob, please update the billing portal."),
            (alex, "Bob needs to deploy the hotfix.")
        ], speakers: [alex, sam])
        #expect(MeetingNotes.updating(nil, from: external, english: false).active(.action).count == 3)
    }

    @Test func untranslatedNonEnglishMeetingReportsClearNoticeInsteadOfNoneIdentified() {
        var meeting = recording([
            (alex, "Ustaliliśmy, że wdrożenie odbędzie się w piątek."),
            (sam, "Wyślę raport budżetowy do zespołu finansowego przed czwartkiem.")
        ], languageIdentifier: "pl_PL")

        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        #expect(notes.skippedNonEnglishCount == 2)
        #expect(meeting.isNonEnglishLanguage)
        #expect(meeting.untranslatedNonEnglishSegmentCount == 2)

        let decisionsReport = meeting.report(.decisions)
        #expect(!decisionsReport.text.contains("None identified."))
        #expect(decisionsReport.text.localizedCaseInsensitiveContains("untranslated"))
        #expect(decisionsReport.text.localizedCaseInsensitiveContains("Polish"))

        let actionsReport = meeting.report(.actions)
        #expect(!actionsReport.text.contains("None identified."))
        #expect(actionsReport.text.localizedCaseInsensitiveContains("untranslated"))

        // Once English translations arrive, English note rules extract decisions and tasks normally.
        meeting.segments[0].translatedText = "We decided that the rollout will happen on Friday."
        meeting.segments[1].translatedText = "I will send the budget report to finance by Thursday."
        meeting.translationTargetLanguage = "en"
        #expect(meeting.untranslatedNonEnglishSegmentCount == 0)
        let translatedNotes = MeetingNotes.updating(nil, from: meeting, english: true)
        #expect(translatedNotes.active(.decision).count == 1)
        #expect(translatedNotes.active(.action).count == 1)
    }

    // MARK: - RecordingSummary Preservation, Purpose & Provenance Fixes (AI #3, AI #6, AI #10)

    @Test func organizedSummaryPreservesAllDecisionsAndActionItemsAndQuotedPurpose() throws {
        let meeting = recording([
            (alex, "Our goal is to lock in the Q4 release checklist and assign every launch task."),
            // 6 distinct active decisions:
            (alex, "We decided to freeze schema migrations on Friday."),
            (sam, "We agreed to keep the legacy billing endpoint through January."),
            (alex, "We approved the redesigned onboarding checklist."),
            (sam, "We decided to postpone dark mode charts until version two point one."),
            (alex, "We settled on Frankfurt for EU data residency."),
            (sam, "We confirmed the rollback threshold at two percent error rate."),
            // 8 distinct active action items:
            (alex, "I will send the customer release notes by Wednesday."),
            (sam, "I will run the staging load test by Thursday."),
            (alex, "I will update the status page template by Tuesday."),
            (sam, "I will archive the deprecated webhook keys tomorrow."),
            (alex, "I will verify the iPad checkout layout before Friday."),
            (sam, "I will publish the API changelog on Monday."),
            (alex, "I will coordinate the support handoff by Thursday afternoon."),
            (sam, "I will prepare the post-launch metrics dashboard by Friday.")
        ])

        let notes = MeetingNotes.updating(nil, from: meeting, english: false)
        #expect(notes.active(.decision).count == 6)
        #expect(notes.active(.action).count == 8)

        let input = SummaryInput(meeting: meeting, notes: notes)
        #expect(input.local.source == .local)
        #expect(input.local.isLocalOnly == true)
        #expect(input.requiredDecisions.count == 6)
        #expect(input.requiredActions.count == 8)

        // Local summary itself retains all 6 decisions and 8 actions.
        let localIDs = Set(input.local.topics.flatMap(\.points).map(\.id))
        for decision in input.requiredDecisions { #expect(localIDs.contains(decision.id)) }
        for action in input.requiredActions { #expect(localIDs.contains(action.id)) }

        // Simulate Apple Intelligence selecting only 1 of 6 decisions and 1 of 8 action items,
        // and trying to replace the transcript-quoted purpose with an invented one.
        let firstDecisionIdx = try #require(input.evidence.firstIndex { $0.id == input.requiredDecisions[0].id }) + 1
        let firstActionIdx = try #require(input.evidence.firstIndex { $0.id == input.requiredActions[0].id }) + 1
        let merged = try #require(input.organized(
            focus: "Q4 release checklist and launch assignments",
            purpose: "Invented unquoted purpose from the model",
            groups: [("Release highlights", [firstDecisionIdx, firstActionIdx])]
        ))

        #expect(merged.source == .appleIntelligence)
        #expect(merged.isLocalOnly == false)
        // Quoted local purpose is preferred over the model's invented purpose.
        #expect(merged.purpose == input.local.purpose)
        #expect(merged.purpose?.contains("lock in the Q4 release checklist") == true)

        // 100% of decisions (6/6) and action items (8/8) must survive in the merged summary.
        let mergedIDs = Set(merged.topics.flatMap(\.points).map(\.id))
        for decision in input.requiredDecisions {
            #expect(mergedIDs.contains(decision.id))
        }
        for action in input.requiredActions {
            #expect(mergedIDs.contains(action.id))
        }
        #expect(merged.isValid(for: meeting.segments))
    }

    @Test func legacyRecordingSummaryJsonDecodesWithoutSourceField() throws {
        let segID = UUID()
        let json = """
        {
          "focus": "Release sync",
          "purpose": "Review launch readiness.",
          "topics": [
            {
              "title": "Launch",
              "points": [
                {
                  "id": "p1",
                  "text": "Staging passed all checks.",
                  "sources": ["\(segID.uuidString)"]
                }
              ]
            }
          ],
          "processed": 1,
          "lastID": "\(segID.uuidString)"
        }
        """
        let decoded = try JSONDecoder().decode(RecordingSummary.self, from: Data(json.utf8))
        #expect(decoded.focus == "Release sync")
        #expect(decoded.source == nil)
        #expect(decoded.omittedCount == nil)
        #expect(decoded.isLocalOnly == false)
    }

    // MARK: - MeetingSummarizer Retrieval, Abstention & Error Mapping (AI #2, AI #6)

    @Test func stemmingAndSynonymsMatchParaphrasedQuestionsAcrossWholeTranscript() {
        #expect(TranscriptSearch.stem("schedule") == TranscriptSearch.stem("scheduled"))
        #expect(TranscriptSearch.stem("schedule") == TranscriptSearch.stem("scheduling"))
        #expect(TranscriptSearch.stem("budget") == TranscriptSearch.stem("budgeting"))
        #expect(TranscriptSearch.stem("migrate") == TranscriptSearch.stem("migration"))
        #expect(TranscriptSearch.stem("blocker") == TranscriptSearch.stem("blockers"))

        let filler = (0..<90).map { i in
            (sam, "General background status update number \(i) about routine office housekeeping and snacks.")
        }
        let meeting = recording(
            [(alex, "We scheduled the database migration and confirmed the quarterly budgeting allocation.")]
            + filler
            + [(sam, "Thanks everyone, talk to you next week.")]
        )
        let rows = TranscriptEvidence.all(in: meeting, english: false)
        let totalBytes = rows.reduce(0) { $0 + $1.label.utf8.count + 10 }
        #expect(totalBytes > 5_200)

        // Stemmed match at the very beginning of a long transcript is retrieved.
        let scheduleHits = TranscriptEvidence.relevant(rows, question: "What is on the schedule for migrating?")
        #expect(scheduleHits.contains { $0.sentence.contains("database migration") })

        // Domain synonym match ("costs" -> "budgeting") at the beginning is retrieved.
        let costHits = TranscriptEvidence.relevant(rows, question: "What did they say about costs?")
        #expect(costHits.contains { $0.sentence.contains("budgeting allocation") })

        // Chunk planner covers early, middle, and late sections of a long transcript.
        let plan = TranscriptEvidence.chunks(rows, budget: 5_200, maxChunks: 6)
        #expect(plan.chunks.count >= 2)
        #expect(plan.searchedCount == rows.count)
    }

    @Test func verifySelectionAbstainsOnUnrelatedQuotesAndReportsCoverage() {
        let meeting = recording([
            (alex, "We decided to freeze schema migrations until Monday."),
            (sam, "I will send the Q4 release notes by Wednesday."),
            (alex, "Staging verification passed all payment webhook tests.")
        ])
        let rows = TranscriptEvidence.all(in: meeting, english: false)

        // Model explicitly abstains -> empty selection.
        #expect(TranscriptEvidence.verifySelection([1], in: rows, question: "When is the schema freeze?", modelAnswered: false).isEmpty)

        // Unrelated question with zero lexical/synonym/semantic match must abstain even if model guessed indices.
        let unrelated = TranscriptEvidence.verifySelection(
            [1, 2],
            in: rows,
            question: "What is the submarine recipe?",
            modelAnswered: true
        )
        #expect(unrelated.isEmpty)

        // When a relevant line exists, unrelated non-adjacent lines selected by the model are dropped.
        let mixed = TranscriptEvidence.verifySelection(
            [1, 3],
            in: rows,
            question: "When are schema migrations frozen?",
            modelAnswered: true
        )
        #expect(mixed.count == 1)
        #expect(mixed[0].sentence.contains("schema migrations"))

        // Coverage messages distinguish full search vs partial search.
        let fullMsg = TranscriptEvidence.abstentionMessage(searched: 12, total: 12)
        #expect(fullMsg.contains("searched all 12 lines"))
        let partialMsg = TranscriptEvidence.abstentionMessage(searched: 30, total: 100)
        #expect(partialMsg.contains("30 of 100 searched lines"))
    }

    @Test func generationErrorsMapToClearUserFacingMessages() {
        let ctx = LanguageModelSession.GenerationError.Context(debugDescription: "test")
        let refusal = LanguageModelSession.GenerationError.Refusal(transcriptEntries: [])

        let langErr = SummarizerError.map(LanguageModelSession.GenerationError.unsupportedLanguageOrLocale(ctx)) as? SummarizerError
        #expect(langErr == .unsupportedLanguage)
        #expect(langErr?.errorDescription?.localizedCaseInsensitiveContains("language") == true)

        let guardrailErr = SummarizerError.map(LanguageModelSession.GenerationError.guardrailViolation(ctx)) as? SummarizerError
        #expect(guardrailErr == .guardrailRefusal)
        #expect(guardrailErr?.errorDescription?.localizedCaseInsensitiveContains("safety filter") == true)

        let refusalErr = SummarizerError.map(LanguageModelSession.GenerationError.refusal(refusal, ctx)) as? SummarizerError
        #expect(refusalErr == .guardrailRefusal)

        let contextErr = SummarizerError.map(LanguageModelSession.GenerationError.exceededContextWindowSize(ctx)) as? SummarizerError
        #expect(contextErr == .contextWindowExceeded)
        #expect(contextErr?.errorDescription?.localizedCaseInsensitiveContains("context limit") == true)

        let assetsErr = SummarizerError.map(LanguageModelSession.GenerationError.assetsUnavailable(ctx)) as? SummarizerError
        #expect(assetsErr == .modelAssetsUnavailable)

        let rateErr = SummarizerError.map(LanguageModelSession.GenerationError.rateLimited(ctx)) as? SummarizerError
        #expect(rateErr == .rateLimited)

        // CancellationError must never be swallowed or rewritten.
        #expect(SummarizerError.map(CancellationError()) is CancellationError)

        // UI helpers classify abstentions and mapped error badges cleanly.
        let abstention = MeetingQAEntry(
            question: "What about submarines?",
            answer: TranscriptEvidence.abstentionMessage(searched: 8, total: 8)
        )
        #expect(LiveMeetingQAView.isAbstention(abstention))

        var cited = MeetingQAEntry(question: "When is launch?", answer: "- [00:05] Alex — Friday.")
        cited.citations = [NoteCitation(line: 0, segmentID: UUID(), time: "00:05")]
        #expect(!LiveMeetingQAView.isAbstention(cited))

        #expect(LiveMeetingQAView.errorBadge(for: SummarizerError.guardrailRefusal.localizedDescription).title == "SAFETY FILTER")
        #expect(LiveMeetingQAView.errorBadge(for: SummarizerError.unsupportedLanguage.localizedDescription).title == "UNSUPPORTED LANGUAGE")
        #expect(LiveMeetingQAView.errorBadge(for: SummarizerError.contextWindowExceeded.localizedDescription).title == "CONTEXT LIMIT")
        #expect(LiveMeetingQAView.errorBadge(for: SummarizerError.rateLimited.localizedDescription).title == "MODEL BUSY")
    }

    // MARK: - ParakeetStream Single-Error Retry & ParakeetModel Cache Recovery (AI #8, AI #11)

    @Test func parakeetStreamRetriesOnceOnTransientDecodeErrorWithoutFailingOver() async {
        struct TransientError: Error {}
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var attempts = 0
            var failures = 0
            var finals: [LiveTranscriptionEvent] = []

            func nextAttempt() -> Int { lock.withLock { attempts += 1; return attempts } }
            func recordFailure() { lock.withLock { failures += 1 } }
            func add(_ event: LiveTranscriptionEvent) {
                if event.isFinal { lock.withLock { finals.append(event) } }
            }
            var snapshot: (attempts: Int, failures: Int, finals: [LiveTranscriptionEvent]) {
                lock.withLock { (attempts, failures, finals) }
            }
        }

        let state = State()
        let stream = ParakeetStream(
            decode: { samples in
                let call = state.nextAttempt()
                // First attempt on window 1 throws a transient error; retry succeeds.
                if call == 1 { throw TransientError() }
                let dur = Double(samples.count) / 16_000
                let text = call == 2 ? "Recovered." : "Continued."
                return [TimedWord(text: text, start: 0, end: dur, confidence: 0.96)]
            },
            onEvent: { state.add($0) },
            onProgress: { _ in },
            onFailure: { state.recordFailure() }
        )

        // Window 1 (fails once, retries and succeeds)
        stream.append([Float](repeating: 0.2, count: 640))
        stream.flush()
        // Window 2 (Ultra must still be active!)
        stream.append([Float](repeating: 0.2, count: 640))
        await stream.finish()

        let result = state.snapshot
        #expect(result.failures == 0)
        #expect(result.attempts == 3)
        #expect(result.finals.map(\.text) == ["Recovered.", "Continued."])
        #expect(result.finals.allSatisfy { $0.engine == .parakeet })
    }

    @Test func parakeetModelRemoveCacheDeletesCorruptedDirectory() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let corruptFile = tempDir.appendingPathComponent("corrupt.bin")
        try Data("truncated".utf8).write(to: corruptFile)
        #expect(FileManager.default.fileExists(atPath: corruptFile.path))

        ParakeetModel.removeCache(at: tempDir)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))

        // Calling again when already absent is a safe no-op.
        ParakeetModel.removeCache(at: tempDir)
    }
}
