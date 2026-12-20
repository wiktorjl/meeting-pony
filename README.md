<img src="assets/icon.png" width="128" height="128" alt="Meeting Pony">

# Meeting Pony

Meeting Pony is a native macOS app for Apple Silicon running macOS 26 or later. Press **Record** to capture all system audio and the default microphone together. On-device transcription and speaker recognition feed live topics, decisions, action items and open questions. Each note links back to the transcript.

![Meeting Pony workspace showing speaker-diarized transcript and on-device AI summary](assets/screenshot-workspace.png)

## Screenshots

### Live Transcription, Speaker Diarization & Live Q&A

![Live conference call transcription with real-time speaker recognition, streaming captions, and the live Ask panel](assets/screenshot-live.png)

### On-Device Q&A Over Your Transcript

![Ask tab answering questions with speaker and timestamp citations directly from the transcript](assets/screenshot-qa.png)

## Key Capabilities

- **System audio and microphone capture**
  - One manual recording captures the system mix and your microphone on separate channels. Notification sounds, media and other apps are included. Meeting Pony excludes its own playback. The microphone follows the system’s default input as headsets connect or disconnect.
  - Both inputs must start before recording begins. After 15 seconds without system audio, Meeting Pony shows a permission reminder. A system tap can deliver silence even when macOS reports a successful start.
  - Core Audio’s real-time callbacks copy samples into a lock-free ring. Conversion, transcription and speaker work run on other queues. Every buffer carries its capture time, and audio lost to a device switch or restart becomes silence of the same length, so the call and the microphone stay on one clock.
  - If call audio or the microphone stops arriving mid-recording, Meeting Pony says so and reconnects (recreating the tap, or moving to the current default input), and clears the notice once audio returns.
  - Imported files are read only as far ahead as transcription and the speaker model have got, so memory stays flat and long recordings keep their speakers apart from the first minute.
- **Live transcription and translation**
  - [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) via [FluidAudio](https://github.com/FluidInference/FluidAudio) is the primary recognizer for supported languages. The app prepares its weights in the background on first use (about 630 MB). Audio stays on this Mac. The language menu shows download status and offers a retry after failure.
  - Apple Speech supplies provisional captions while Ultra processes each input independently. Ultra finalizes text at pauses in speech and processes continuous speech in windows of up to nine seconds. Its word timings and confidence scores feed speaker attribution, transcript review and Live Notes. Pause and Stop flush the remaining speech.
  - If the selected language is unsupported by Ultra or a recording starts during the download, Apple Speech handles that input for the session. Apple can also fill gaps or take over after a recognition failure. A finalized passage only enters the transcript once. The live header identifies the active engine.
  - On-device **Live Translate to English** translates non-English live captions and finalized turns using Apple's `Translation` framework, with an **English Only** toggle in the language menu and transcript header for display, copy and export. Notes and queries use available English translations, falling back to the original sentence when needed.
  - Meters, clock and live captions live in small isolated observable objects (`LiveMeters`, `LiveCaptions`) updated at 20 Hz, so live updates never re-render the whole window.
- **Speaker Recognition (`VoiceDiarizer` + `SpeakerActivityStream`)**:
  - NVIDIA Nemotron 3 Diarization (CoreML via [FluidAudio](https://github.com/FluidInference/FluidAudio); ~190 MB downloaded once on first launch) reports who is speaking every 10 ms, ~1 s behind the audio, for up to 8 speakers per audio channel. Each committed sentence is attributed word by word and split where the speaker changes.
  - Measured on real meeting audio (AMI), share of transcribed speech credited to the wrong person: 2.9 % for a 4-person meeting (per-sentence voiceprints: ~30 %) and 5.2 % for an 8-person mix (Streaming Sortformer, limited to 4 speakers, put ~25 % of that speech on the wrong person).
  - Falls back to per-sentence WeSpeaker embeddings, then MFCC/pitch voiceprints, if the model can't be loaded.
  - Each finalized sentence keeps its own time range, speaker and identifier. Consecutive sentences from the same speaker flow into short paragraphs. Click a sentence to edit just those words. A word or sentence without reliable voice evidence can appear as **Unidentified**. Its menu can assign just that line to a known or newly named speaker.
  - Meeting Pony checks whether the microphone is hearing system playback. It compares acoustic delays, word order and speech times across inputs, even when one recognizer finishes first or splits a sentence differently. Different speakers can still have simultaneous live captions.
  - **Remember this voice** saves a speaker profile locally. Automatic names are rechecked as more clear audio arrives. Manual names and confirmations take priority.
- **Live Notes, Ask and Summary**
  - **Notes** updates automatically from finalized sentences. Open it in either window layout. During live recording, wider windows also show notes beside the transcript. The current topic, key points, active decisions, assignments, owners, dates and outstanding questions are available during recording and in saved meetings. Expand **Earlier topics**, **Evidence** and **History** to inspect revisions, completed tasks, rejected proposals and answers. Click a timestamp to jump to the supporting sentence. This pauses transcript auto-follow.
  - Topic titles and key points come from the transcript. The classifier recognizes explicit English phrasing and uses available English translations. It can miss implicit commitments, indirect answers and changes of subject. Relative dates stay as spoken. Check the linked evidence when wording, identity or timing is uncertain.
  - **Ask** offers Catch Up, Actions, Decisions and Open Questions during a call. These use the same notes, without waiting for Apple Intelligence. A typed question uses the on-device language model to select transcript evidence. The app displays the selected sentences and checks their references. Unfinished captions and previous answers are excluded. Queries can be cancelled and time out after 12 seconds.
  - **Summary** generates meeting notes, action items, a brief, minutes or a follow-up email from the current notes. **Custom** uses Apple Intelligence to draft text with supporting references. Check generated wording against the sources. A saved answer or digest is a snapshot and can be marked as outdated after edits.
  - Notes, transcript corrections and source references are saved with the meeting. Older recordings build notes when opened. A legacy paragraph without individual sentence times links to the start of its saved transcript line.

## Using It

1. Press **Record** (⌘R) to capture **All System Audio + My Mic**. While startup is in progress, **Cancel** (⌘R) stops it before inputs open.
2. Follow the discussion in **Notes**, catch up in **Ask** or generate a recap in **Summary**.
3. Press **Stop** (⌘R) when done.

**Your microphone is recorded even when you’re muted in a call.** Pause recording to release both inputs. Only record with permission. The app ignores older app-specific, microphone and automatic recording preferences. Existing recording labels are preserved.

Before recording or importing, you can open **Meeting Vocabulary…** in the language menu. Apple Speech uses names and terms as hints, including saved speaker names. An explicit rule such as `fig ma => Figma` corrects text from either engine. The list applies to the next recording or import.

Use the **File** menu to **Transcribe Audio File…** (⌘O) or **Run Demo Call**. Neither opens a live input. Right-click a recording to rename it, copy or export Markdown, or delete it.

### Pausing and resuming

Click **Pause** in the toolbar or press **⇧⌘P**. Meeting Pony releases its microphone and system audio inputs and freezes the timer. Words captured before the pause can still finish transcribing. Choose **Resume** or press **⇧⌘P** again to continue the same recording with the same speakers. **Stop** (⌘R) also works while paused. The menu bar offers the same controls. Demos and imported files pause playback at the current position.

### Correcting a transcript

If playback was transcribed twice, Meeting Pony keeps the system copy and hides likely mic repeats from the transcript, speaker history, Live Notes and exports. This also applies to older recordings with both inputs. If you think it hid real speech, open the saved transcript in the expanded window and click **Show original** near the title. **Hide repeated microphone audio** reapplies the filter. Original sentences, times and speaker assignments are retained. Previously generated summaries and answers remain snapshots.

Click **Check words** in Notes or on a low-confidence line to compare the original and any alternate transcription. These sentences stay out of Live Notes, quick queries and built-in digests until you confirm or correct them. Free-form evidence search can still show flagged sentences. Keep the original, use the second pass or edit it yourself. Meeting Pony reviews short, uncertain clips in a bounded background queue. An installed Apple dictation pack provides an alternate reading when available. Suggestions only change the transcript if you accept them. A busy import may have flagged lines without suggestions.

In **Calls** or **Voices**, click a sentence to edit it in place. Press **Return** or click **Save** to keep the correction. Press **Escape** or click **Cancel** to discard it. Use **⌘Z** to undo a saved edit.

During a call, you can correct the words already transcribed. Gray live captions become editable once they settle. New speech that arrives while you type stays in the transcript. Corrections apply to that line in both views, search, exports, and future answers and summaries. Correcting an original line discards its old English translation and translates the corrected line again. With **English Only** on, an edit changes the English translation and leaves the original line as it was. A summary generated before an edit is marked as such in the app and in exports; generate a new one to include the edits.

Exports and copied summaries keep the model’s formatting, but images, raw HTML and links are written as plain text, so another Markdown app won’t load anything from them. In the app, links in summaries and answers show their address and don’t open.

### Remembering speakers

1. During a recording or just after stopping, click a speaker above the transcript, or click their name on a line and choose **Rename or Remember Voice…**.
2. Enter their name, turn on **Remember this voice**, and choose **Save & Remember**. It is off by default, so **Save Name** changes the name in this recording only. A voiceprint is biometric data, so only save voices with permission. If you name someone early in a recording, Meeting Pony saves their voice after it hears a few seconds of clear speech. Entering a name that is already saved adds this sample to that profile.
3. In later meetings, clear matches get their saved names automatically. Click **Possibly …** to review a suggestion. **Confirm** applies the name and updates the voiceprint. **Wrong Speaker** restores the original label, and **Dismiss** clears a suggestion. You can also confirm a speaker against an existing profile manually.

The app needs a few seconds of clear speech and the on-device WeSpeaker model. Both inputs support voice matching. Unsaved voiceprints stay in memory until the next recording, deletion of the recording, or app exit. Older transcripts have no audio to learn from. You can import the original audio again if you have it.

### Browsing a speaker’s history

Choose **Voices** next to **Calls** in the sidebar and select a saved speaker. Their words are grouped by meeting, newest first. Search for a phrase or meeting title, then click a timestamp to jump to the highlighted line in the full transcript. You can also click a linked speaker’s name in a transcript and choose **View Across Meetings**.

Older recordings may only have a name. When that name uniquely matches a saved speaker, the meeting shows **Name only**. Choose **Link Speaker** to confirm the connection or **Exclude** to leave those lines out. To link a different name in an archived recording, click the name and choose **Rename or Remember Voice…** → **Link to speaker history…**. Linking a recording leaves the transcript and voiceprint unchanged.

Use the **…** menu beside a speaker’s name in **Voices** to rename, merge, or forget a profile. Renaming keeps the history together, merging combines histories, and forgetting removes the links. The original transcripts keep their names and text. Deleting a recording removes its lines from the history and leaves saved profiles available.

Saved names and numerical voiceprints stay on this Mac in `~/Library/Application Support/MeetingPony/voices/`. Profiles contain no audio. Meeting files use a profile ID to connect speakers across recordings. Voiceprints stay out of meeting files and exports.

## Build & Run

```bash
# Build, sign, and package build/MeetingPony.app
./scripts/bundle.sh

# Launch the macOS desktop app
open build/MeetingPony.app

# Or launch directly into the interactive 3-speaker live demo
open build/MeetingPony.app --args --auto-demo

# Verify transcription, seven speaker turns, the demo decision, task owners, dates and sources
build/MeetingPony.app/Contents/MacOS/MeetingPony --verify-pipeline
```

### Packaging for Distribution

```bash
# dist/MeetingPony-<version>-macos-arm64.{dmg,zip,sha256}  (drag-to-Applications DMG)
./scripts/package.sh

# Signed with Developer ID, notarized and stapled
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE=meetingpony EXPECT_TEAM_ID=TEAMID VERSION=1.2.0 ./scripts/package.sh
```

`VERSION` defaults to the latest `v*` git tag (else `1.0.0`); the build number is the commit count. `NOTARY_PROFILE` is a keychain profile created once with `xcrun notarytool store-credentials`. Without `SIGN_IDENTITY` the app is ad-hoc signed: Gatekeeper blocks it on other Macs until the user clicks **Open Anyway** in System Settings → Privacy & Security.

Every build, ad-hoc included, is signed with the hardened runtime by `scripts/sign.sh`, and `scripts/verify-signature.sh` refuses a bundle without it. Without the hardened runtime, other software on the Mac could load code into Meeting Pony and use the microphone and system-audio permissions you granted it. Packages leave out the diagnostic modes below; `./scripts/bundle.sh` builds keep them.

### Releases

Every branch push builds an Apple Silicon DMG. Open [Build macOS DMG](https://github.com/wiktorjl/meeting-pony/actions/workflows/build-dmg.yml), select a successful run, and download **MeetingPony-macos-arm64**. Extract the artifact, open the `.dmg`, and drag **Meeting Pony** into **Applications**.

Every push to `main` updates the rolling **Latest Build** pre-release, and a `v*` tag publishes a versioned release. The build job has read-only repository access. A separate publish job verifies the build, then signs and publishes it. To ship Developer ID-signed, notarized releases, add these repository secrets:

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE_P12` | Base64 of your *Developer ID Application* certificate exported as `.p12` |
| `MACOS_CERTIFICATE_PASSWORD` | Password of that `.p12` |
| `MACOS_SIGN_IDENTITY` | e.g. `Developer ID Application: Your Name (TEAMID)` |
| `NOTARY_APPLE_ID` | Apple ID used for notarization |
| `NOTARY_TEAM_ID` | Your Team ID |
| `NOTARY_PASSWORD` | An app-specific password for that Apple ID |

With them, a release is published only if signing, notarization and the Gatekeeper check all pass. Without them, releases stay ad-hoc signed (with the hardened runtime) and their notes explain **Open Anyway**.

### Diagnostics

```bash
# Run local tests, then opt into speech, speaker, translation and on-device query replays
./scripts/test.sh
MEETINGPONY_TEST_MODELS=1 ./scripts/test.sh

# Compare word error rates and terminology on the bundled three-voice demo.
# Compares the live processing path with Apple Speech and Dictation. Downloads Ultra if absent.
MEETINGPONY_BENCHMARK=1 ./scripts/test.sh --filter compareRecognizers

# Diagnostic modes and MEETINGPONY_* variables work in ./scripts/bundle.sh builds, not in packages
BIN=build/MeetingPony.app/Contents/MacOS/MeetingPony
# Stream a WAV at 1x and log when each live/final update arrives vs. audio position
$BIN --latency-probe call.wav app          # modes: app | dictation | speech
# Transcribe + diarize a WAV as fast as possible and print speaker per sentence
$BIN --latency-probe call.wav diarize
# Run a FluidAudio diarizer over a WAV and print `SEG start end speaker` lines (score against an RTTM)
$BIN --diarize-eval meeting.wav nemotron-fast   # nemotron-fast | nemotron-low | sortformer | lseend-dihard3 | lseend-ami | offline (EVAL_ARGMAX=1: label every active frame)
# Pairwise speaker-embedding similarity between 16 kHz mono WAVs
$BIN --embed-matrix a.wav b.wav c.wav
# Log UI apply delays and main-thread stalls while the app runs (timings and word counts, no transcript text)
MEETINGPONY_PERF_LOG="$TMPDIR/perf.log" MEETINGPONY_DEMO_SPEED=1 $BIN --auto-demo
# ...and capture a main-thread stack whenever the UI is blocked for more than 300 ms
mkdir -p "$TMPDIR/stalls"
MEETINGPONY_STALL_SAMPLE_DIR="$TMPDIR/stalls" MEETINGPONY_PERF_LOG="$TMPDIR/perf.log" $BIN --auto-demo
```

## macOS Permissions

Live recording requires two macOS permissions.

1. **System Audio Recording** lets Meeting Pony capture the system mix. Find it in System Settings → Privacy & Security → Screen & System Audio Recording. Without `SIGN_IDENTITY`, builds are ad-hoc signed, so macOS may treat each rebuild as a new app and give it silence even though the old entry still looks allowed. If a recording warns that no call audio arrived, remove Meeting Pony from that list and allow it again.
2. **Microphone** lets Meeting Pony transcribe voices near the default input. If access is denied, enable Meeting Pony in System Settings → Privacy & Security → Microphone and start recording again.
