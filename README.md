<img src="assets/icon.png" width="128" height="128" alt="Meeting Pony">

# Meeting Pony

Meeting Pony is a native app for Apple Silicon Macs running macOS 26 or later. Record system audio, your microphone, or both. Follow a speaker-labeled transcript as it comes in, open the automatically updating **Summary**, or use **Ask** to find decisions and action items with links to the original sentences. Transcription, speaker recognition and summaries run on your Mac. Meeting Pony stores transcripts locally. It doesn’t save audio unless you turn on **Save Audio for Replay**.

![Meeting Pony’s Tracks sidebar and replay controls, with Priya’s current sentence highlighted in the transcript](assets/screenshot-workspace.png)

Download the Apple Silicon DMG from [Releases](https://github.com/wiktorjl/meeting-pony/releases), open it, and drag **Meeting Pony** into **Applications**.

## Screenshots

These screenshots use fictional meetings. With [audio replay](#replaying-audio) enabled, click a timestamp to hear the highlighted sentence.

### Automatic summary

![The Overview template groups launch decisions and tasks by topic, with speaker names and timestamps linking back to the transcript](assets/screenshot-summary.png)

### Ask across meetings

![Ask with All Calls selected, showing Daniel’s commitments from three meetings and a timestamp for each answer](assets/screenshot-qa.png)

### Personal notes

![Notes from launch planning, with timestamps on two notes written during the call and a follow-up added afterward](assets/screenshot-notes.png)

### Compact Call Deck

<img src="assets/screenshot-live.png" width="400" alt="Compact Call Deck showing recording controls, a speaker-labeled transcript and a live caption">

## Key Capabilities

- **System audio and microphone capture**
  - Choose **System + Mic (Calls)**, **System Audio Only** or **Microphone Only**. Meeting Pony remembers your choice and opens only the inputs you select. In combined mode it captures each input on a separate channel.
  - System audio includes the whole system mix, including notification sounds, media and other apps. Meeting Pony excludes its own playback. The microphone follows the system’s default input as headsets connect or disconnect.
  - The selected inputs must start before recording begins. With system audio enabled, Meeting Pony shows a permission reminder after 15 seconds without system audio. A system tap can deliver silence even when macOS reports a successful start.
  - Core Audio’s real-time callbacks copy samples into a lock-free ring. Conversion, transcription and speaker work run on other queues. Every buffer carries its capture time, and audio lost to a device switch or restart becomes silence of the same length, so the call and the microphone stay on one clock.
  - If call audio or the microphone stops arriving mid-recording, Meeting Pony says so and reconnects (recreating the tap, or moving to the current default input), and clears the notice once audio returns.
  - Imported files are read only as far ahead as transcription and the speaker model have got, so memory stays flat and long recordings keep their speakers apart from the first minute.
- **Call prompts**
  - When another app starts using a microphone, Meeting Pony offers to record the call. When that call ends, it offers to stop. It never starts or stops a recording by itself.
  - The prompt names the app you know, even when a browser or an Electron app uses the microphone from a helper process. Siri, dictation, Voice Memos, QuickTime Player and common recorders are ignored.
- **Live transcription and translation**
  - [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) via [FluidAudio](https://github.com/FluidInference/FluidAudio) is the primary recognizer for supported languages. The app prepares its weights in the background on first use (about 630 MB). Audio stays on this Mac. The language menu shows download status and offers a retry after failure.
  - Apple Speech supplies provisional captions while Ultra processes each input independently. Ultra finalizes text at pauses and uses overlapping windows with word-aligned boundaries during continuous speech. Its word timings and confidence scores feed speaker attribution, transcript review and summaries. Pause and Stop flush the remaining speech.
  - If the selected language is unsupported by Ultra or a recording starts during the download, Apple Speech handles that input for the session. Apple can also fill gaps or take over after a recognition failure. A finalized passage only enters the transcript once. The live header identifies the active engine.
  - On-device **Live Translate to English** translates non-English live captions and finalized turns using Apple's `Translation` framework, with an **English Only** toggle in the language menu and transcript header for display, copy and export. Summary and Ask use available English translations, falling back to the original sentence when needed.
  - Meters, clock and live captions live in small isolated observable objects (`LiveMeters`, `LiveCaptions`) updated at 20 Hz, so live updates never re-render the whole window.
- **Speaker Recognition (`VoiceDiarizer` + `SpeakerActivityStream`)**:
  - NVIDIA Nemotron 3 Diarization (CoreML via [FluidAudio](https://github.com/FluidInference/FluidAudio); ~190 MB downloaded once on first launch) reports who is speaking every 10 ms, ~1 s behind the audio, for up to 8 speakers per audio channel. Each committed sentence is attributed word by word and split where the speaker changes.
  - Measured on real meeting audio (AMI), share of transcribed speech credited to the wrong person: 2.9 % for a 4-person meeting (per-sentence voiceprints: ~30 %) and 5.2 % for an 8-person mix (Streaming Sortformer, limited to 4 speakers, put ~25 % of that speech on the wrong person).
  - Falls back to per-sentence WeSpeaker embeddings, then MFCC/pitch voiceprints, if the model can't be loaded.
  - Each finalized sentence keeps its own time range, speaker and identifier. Consecutive sentences from the same speaker flow into short paragraphs. Click a sentence to edit just those words. A word or sentence without reliable voice evidence can appear as **Unidentified**. Its menu can assign just that line to a known or newly named speaker.
  - In combined mode, Meeting Pony compares acoustic delays, word order and speech times across inputs to suppress duplicate mic echoes, including repeats split across sentences or speaker turns. Different speakers can still have simultaneous live captions.
  - **Remember this voice** saves a speaker profile locally. Automatic names are rechecked as more clear audio arrives. Manual names and confirmations take priority.
- **Summary and Ask**
  - **Summary** checks for newly finalized speech every five seconds during recording and refreshes when you pause or stop. It shows the recording’s focus, its purpose when clear, and key points grouped by topic. Click a speaker and timestamp to jump to the supporting sentence or copy the summary with its timestamps.
  - Meeting Pony builds a local summary from confirmed transcript text and uses Apple Intelligence to refine the organization when available. The local summary and quick answers use explicit English phrasing and available English translations. Relative dates stay as spoken.
  - **Ask** offers quick prompts for catching up, finding action items and decisions, and tracking open questions. Quick prompts work without Apple Intelligence. Free-form questions use Apple Intelligence to select evidence from the finalized transcript. You can cancel a query, and it times out after 12 seconds.
  - Summary, Q&A and transcript corrections are saved with the meeting. Older transcripts build a summary when opened. Any previously generated digest stays available under **Previously saved summary**. Saved answers are snapshots.
  - **Templates** in the Summary bar show the same meeting as notes, action items, a brief, detailed minutes or a follow-up email. They use fixed rules, need no Apple Intelligence and stay up to date as the transcript changes. Your choice applies to every meeting until you pick another.
  - **All calls** in **Ask** searches every saved meeting. Name a person, a topic or a period, such as “What did Sarah promise last week?”. Lists of action items, decisions and open questions work without Apple Intelligence. Other questions use it to pick the best-matching sentences, and every answer quotes the original with a link to its meeting. These answers are cleared when you quit.
- **Your own notes**
  - Type notes in the **Notes** tab during or after a call. A note written while recording is linked to the moment you started typing it. Notes appear in Summary, search, Ask, exports, and the Notes and Minutes templates. They stay out of the follow-up email.
- **Audio replay (optional)**
  - With **Save Audio for Replay** on, new recordings keep their audio. Click a timestamp to hear that moment, and follow the highlighted line as it plays.
- **Automatic export (optional)**
  - Pick a folder, such as one in an Obsidian vault, and each finished recording or import is saved there as a Markdown file. The file follows later changes to the meeting until you edit it yourself.
- **Compact controls and transcript archive**
  - Click **MINI** or press **⇧⌘M** to switch to the **Compact Call Deck** for live captions, recording controls, Summary and quick questions. Click **FULL** to return to the expanded workspace. Use **Float Window on Top** in the View menu to keep the deck above other windows.
  - In the expanded **Tracks** sidebar, active recordings appear above dated sections such as **Today**, **Yesterday** and **Past Week**. Search by title, speaker or transcript text, or filter by tag. Remove a single transcript, a whole section or all saved matches. The **Undo** toast restores the most recent removal for five seconds.

## Using It

1. Choose an audio source beside **REC**, in **File → Audio Source**, or from the menu bar icon. **System + Mic (Calls)** is the default. **System Audio Only** captures playback without opening the mic. **Microphone Only** uses the default mic for in-person conversations or dictation.
2. Press **REC** (⌘R). During startup, **Cancel** (⌘R) cancels the recording.
3. Follow the discussion in **Transcript**, open **Summary** for key points, or use **Ask** for source-linked answers.
4. Press **Stop** (⌘R) when done.

**When your selected source includes the microphone, Meeting Pony records it even if you’re muted in a call.** Only record with permission.

Before recording or importing, you can open **Meeting Vocabulary…** in the language menu. Apple Speech uses names and terms as hints, including saved speaker names. An explicit rule such as `fig ma => Figma` corrects text from either engine. The list applies to the next recording or import.

To transcribe an existing recording, drop an audio or video file on the window, click **IMPORT**, or choose **File → Transcribe Audio File…** (⌘O). Files are transcribed one at a time, and only while nothing is recording. **File → Run Demo Call** plays the bundled sample. Right-click a saved transcript to rename it, add tags, copy it as Markdown, export it or remove it. To clear a dated section, click the trash icon beside its heading. With a search or tag filter active, bulk removal applies to the visible saved matches.

### Call prompts

After another app has used a microphone for about 3 seconds, a small prompt appears at the top right of the screen. It leaves the keyboard with your call.

<img src="assets/screenshot-call-start.png" width="330" alt="Meeting Pony offers to record a FaceTime call, dismiss the prompt or silence future prompts for FaceTime">

- **Record** does the same as **REC** and uses your chosen audio source. With **Microphone Only**, the prompt reminds you that the other side of the call won’t be recorded.
- **Not Now** keeps the prompt away until that app has been off the microphone for a minute. The prompt also goes away after 20 seconds, or when the app stops using the microphone.
- **Don’t Ask for …** silences that app. To undo it, choose the app in **File → Silenced Apps**.

A browser may be using the microphone for something other than a call, so its prompt asks whether you’re on one.

When the app has been off the microphone for about 10 seconds during a recording, Meeting Pony offers to stop. This also works for recordings you started yourself, and while paused. The offer stays until you answer it or the app uses the microphone again. An app that first uses the microphone after you started recording counts as the call once it has used it for 30 seconds.

<img src="assets/screenshot-call-end.png" width="330" alt="When the FaceTime call appears to end, Meeting Pony offers Stop and Keep Recording">

To turn all of this off, uncheck **Offer to Record Calls** in the **File** menu or the audio source menu.

### Pausing and resuming

Click **Pause** in the toolbar or press **⇧⌘P**. Meeting Pony releases the selected inputs and freezes the timer. Words captured before the pause can still finish transcribing. Choose **Resume** or press **⇧⌘P** again to continue the same recording with the same speakers. **Stop** (⌘R) also works while paused. The menu bar offers the same controls. Demos and imported files pause at the current position.

### Replaying audio

Saving audio is off by default. Turn on **Save Audio for Replay** in the audio source menu before you record. Meeting Pony then mixes the selected inputs into one compressed file per meeting, about 15 MB an hour, in `~/Library/Application Support/MeetingPony/audio/`. Earlier recordings have no audio to replay.

Open the meeting and use the bar above it to play, skip 15 seconds or change the speed. Playback is unavailable while anything is recording, because the microphone would pick it up. Right-click a meeting to show its audio in Finder or delete only the audio. Deleting a meeting moves its audio to the Trash once the time to undo has passed.

### Exporting to a folder automatically

Automatic export is off by default. Choose **File → Automatic Export → Choose Folder…**, or use the same entry in the **EXPORT** menu. Recordings and imports that finish from then on are saved there as `2026-03-04 0905 Title.md`, or `2026-03-04 0905 Meeting.md` until you name the meeting. Earlier meetings, the demo call, and meetings with no transcript or notes are left out. The same menu shows the folder in Finder, changes it or turns export off.

Exported files are plain text. Any app that can open the folder can read them, and iCloud Drive, Dropbox or another sync service uploads them if the folder is synced.

Meeting Pony updates a file when the summary is refined or you change the title, words, speaker names or notes. A new title also renames the file if that name is free. **If you edit, move, rename or delete an exported file, Meeting Pony leaves it alone and stops updating that meeting’s file.** Your edits stay in that file and don’t change the meeting in the app. To get a newer copy, use **Export Markdown…**. Files the app didn’t write are never replaced.

Removing a meeting in the app keeps its exported file. If you switch folders, files in the old folder stay there and are no longer updated. If the folder is missing or can’t be written to, Meeting Pony shows a message, keeps the meeting, and tries again at the next export or launch. It never recreates a missing folder.

### Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘R | Start, cancel or stop recording |
| ⇧⌘P | Pause or resume recording |
| ⌘1 / ⌘2 / ⌘3 / ⌘4 | Transcript, Summary, Ask, Notes |
| ⇧⌘N | Add a note |
| ⌘K / ⇧⌘K | Ask about this call / all calls |
| ⌘F | Search transcripts |
| ⌥⌘↑ / ⌥⌘↓ | Previous / next call |
| ⌘P | Play or pause saved audio |
| ⌥⌘← / ⌥⌘→ | Skip back / forward 15 seconds |
| ⇧⌘C / ⇧⌘E | Copy as Markdown / export |
| ⌘O | Transcribe an audio file |
| ⇧⌘M | Switch between the mini and full deck |

They work while Meeting Pony is the active app.

### Older versions

A meeting with your own notes is saved in a newer file format. Older copies of Meeting Pony can’t save changes to it, which keeps them from dropping your notes.

### Correcting a transcript

If playback was transcribed twice, Meeting Pony keeps the system copy and hides likely mic repeats from the transcript, speaker history, Summary and exports. This also applies to older recordings with both inputs. If you think it hid real speech, open the saved transcript in the expanded window and click **Show original** near the title. **Hide repeated microphone audio** reapplies the filter. Original sentences, times and speaker assignments are retained.

Click **Check words** in **Summary** or on a low-confidence line to compare the original and any alternate transcription. These sentences enter the summary and quick answers after you confirm or correct them. Free-form evidence search can still show flagged sentences. Keep the original, use the second pass or edit it yourself. Meeting Pony reviews short, uncertain clips in a bounded background queue. An installed Apple dictation pack provides an alternate reading when available. A busy import may have flagged lines without suggestions.

In **Transcript** or **Voices**, click a sentence to edit it in place. Press **Return** or click **Save** to keep the correction. Press **Escape** or click **Cancel** to discard it. Use **⌘Z** to undo a saved edit.

During a call, you can correct the words already transcribed. Gray live captions become editable once they settle. New speech that arrives while you type stays in the transcript. Corrections apply to that line in both views, search, exports, future answers and the automatic summary. Correcting an original line discards its old English translation and translates the corrected line again. With **English Only** on, an edit changes the English translation and leaves the original line as it was.

Exports and copied summaries keep the model’s formatting, but images, raw HTML and links are written as plain text, so another Markdown app won’t load anything from them. In the app, links in summaries and answers show their address and don’t open.

### Remembering speakers

1. During a recording or just after stopping, click a speaker above the transcript, or click their name on a line and choose **Rename or Remember Voice…**.
2. Enter their name, turn on **Remember this voice**, and choose **Save & Remember**. It is off by default, so **Save Name** changes the name in this recording only. A voiceprint is biometric data, so only save voices with permission. If you name someone early in a recording, Meeting Pony saves their voice after it hears a few seconds of clear speech. Entering a name that is already saved adds this sample to that profile.
3. In later meetings, clear matches get their saved names automatically. Click **Possibly …** to review a suggestion. **Confirm** applies the name and updates the voiceprint. **Wrong Speaker** restores the original label, and **Dismiss** clears a suggestion. You can also confirm a speaker against an existing profile manually.

The app needs a few seconds of clear speech and the on-device WeSpeaker model. Both inputs support voice matching. Unsaved voiceprints stay in memory until the next recording, deletion of the recording, or app exit. Voices can’t be learned from older transcripts. You can import the original audio again if you have it.

### Browsing a speaker’s history

Choose **Voices** next to **Tracks** in the sidebar and select a saved speaker. Their words are grouped by meeting, newest first. Search for a phrase or meeting title, then click a timestamp to jump to the highlighted line in the full transcript. You can also click a linked speaker’s name in a transcript and choose **View Across Meetings**.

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

# Import a clip with audio saving on, and check that the saved audio lines up with the transcript
MEETINGPONY_TEST_SAVED_AUDIO=1 ./scripts/test.sh --filter savedDemoAudio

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

Live recording requires permission for the inputs you select. **System + Mic (Calls)** uses both permissions.

1. **System Audio Recording** lets Meeting Pony capture the system mix. Find it in System Settings → Privacy & Security → Screen & System Audio Recording. Without `SIGN_IDENTITY`, builds are ad-hoc signed, so macOS may treat each rebuild as a new app and give it silence even though the old entry still looks allowed. If a recording warns that no call audio arrived, remove Meeting Pony from that list and allow it again.
2. **Microphone** lets Meeting Pony transcribe voices near the default input. If access is denied, enable Meeting Pony in System Settings → Privacy & Security → Microphone and start recording again.

Call prompts need no permission. Meeting Pony asks Core Audio which apps are using a microphone. It doesn’t open the microphone or listen to do this.
