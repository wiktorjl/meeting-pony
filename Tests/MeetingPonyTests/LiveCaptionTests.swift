import Foundation
import Testing
@testable import MeetingPony

struct LiveCaptionTests {
    @Test func speechFillsGapsWithoutOverwritingFasterDictation() {
        var filter = LiveResultFilter()
        #expect(filter.accept("Good", from: .speech, start: 0, end: 1) == true)
        #expect(filter.accept("Good morning", from: .dictation, start: 0, end: 1.4) == true)
        #expect(filter.accept("Good", from: .speech, start: 0, end: 1.5) == false)
        #expect(filter.accept("Good morning", from: .dictation, start: 0, end: 1.6) == false)
        #expect(filter.accept("Good morning everyone", from: .speech, start: 0, end: 2.4) == true)
        #expect(filter.accept("Good morning", from: .dictation, start: 0, end: 1.9) == false)
        #expect(filter.accept("Good morning everyone thanks", from: .dictation, start: 0, end: 2.8) == true)
    }

    @Test func staleDictationCannotBlockTheNextSentence() {
        var filter = LiveResultFilter()
        #expect(filter.accept("Yes", from: .dictation, start: 0, end: 1.5) == true)
        #expect(filter.utterance == 0)
        #expect(filter.finalize(through: 2) == 0)
        #expect(filter.utterance == 1)
        #expect(filter.accept("Yes we can", from: .dictation, start: 0, end: 3) == false)
        #expect(filter.accept("Yes", from: .dictation, start: 1.9, end: 2) == false)
        #expect(filter.accept("We can", from: .speech, start: 2, end: 3) == true)
        #expect(filter.accept("We can ship", from: .speech, start: 2, end: 4) == true)
        #expect(filter.finalize(through: 4) == 1)
        #expect(filter.accept("We can ship", from: .dictation, start: 4, end: 5) == true)
        #expect(filter.utterance == 2)
    }

    @MainActor @Test func delayedFinalOnlyRemovesTheMatchingCaption() {
        let captions = LiveCaptions()
        // The final for sentence 1 is still being attributed when sentence 2 starts.
        let remote = VolatileCaption(id: "remote", speakerId: UUID(), speakerLabel: "Speaker 2", colorHex: "#000000",
                                     text: "네", translatedText: "Yes", startTime: 2, source: .remoteCall,
                                     translatesToEnglish: true, utterance: 2)
        let mic = VolatileCaption(id: "local", speakerId: UUID(), speakerLabel: "You", colorHex: "#000000",
                                  text: "I can", startTime: 1, source: .localMicrophone, utterance: 1)
        captions.upsert(remote)
        captions.upsert(mic)
        #expect(!captions.remove(id: "remote", through: 1))
        #expect(captions.items == [remote, mic])
        #expect(captions.remove(id: "remote", through: 2))
        #expect(captions.items == [mic])
        #expect(!captions.remove(id: "local", through: 0))
        #expect(captions.remove(id: "local", through: 3))
        #expect(captions.items.isEmpty)
    }

    @Test func englishOnlyUsesTheLanguageOfEachAudioInput() {
        var mic = VolatileCaption(id: "local", speakerId: UUID(), speakerLabel: "You", colorHex: "#000000",
                                  text: "I can", startTime: 1, source: .localMicrophone)
        #expect(mic.displayText(englishOnly: true) == "I can")
        mic.text = "I can join"
        #expect(mic.displayText(englishOnly: true) == "I can join")
        var remote = VolatileCaption(id: "remote", speakerId: UUID(), speakerLabel: "Speaker 1", colorHex: "#000000",
                                     text: "Tak", startTime: 0, source: .remoteCall, translatesToEnglish: true)
        #expect(remote.displayText(englishOnly: true) == nil)
        #expect(remote.displayText(englishOnly: false) == "Tak")
        remote.translatedText = "Yes"
        #expect(remote.displayText(englishOnly: true) == "Yes")
    }
}
