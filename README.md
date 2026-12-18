<img src="assets/icon.png" width="128" height="128" alt="Meeting Pony">

# Meeting Pony

A native macOS desktop app (macOS 26+, Apple Silicon) that listens to conference calls (**Zoom, Google Meet, Microsoft Teams, Slack Huddles, FaceTime, Webex, Discord, or All System Audio**), transcribes conversations live on-device, recognizes speakers acoustically, lets you ask live questions as the transcript streams in, and summarizes recordings on demand with a template or your own prompt.

![Meeting Pony workspace showing speaker-diarized transcript and on-device AI summary](assets/screenshot-workspace.png)

## Screenshots

### Live Transcription, Speaker Diarization & Live Q&A

![Live conference call transcription with real-time speaker recognition, streaming captions, and the live Ask panel](assets/screenshot-live.png)

### On-Device Q&A Over Your Transcript

![Ask tab answering questions with speaker and timestamp citations directly from the transcript](assets/screenshot-qa.png)

## Key Capabilities

- **Conference Call Audio Capture (`CoreAudioProcessTap` + `MicrophoneCapture`)**:
  - Uses macOS Core Audio Process Taps (`AudioHardwareCreateProcessTap` + `CATapDescription`) to capture system or per-app call audio directly — no Screen Recording permission or third-party virtual audio drivers (like BlackHole) required.
  - Capturing one app includes the processes that actually play its calls: helpers inside the app (browsers and Electron apps such as Chrome, Teams, Slack and Discord, and Zoom's meeting helpers), FaceTime's `avconferenced`, and Safari's WebKit GPU process (shared with other WebKit apps). Helpers that start playing after recording begins are added within a second.
  - If no call audio arrives in the first 15 seconds, Meeting Pony says so. macOS gives a tap without **System Audio Recording** permission silence rather than an error, which would leave only your microphone in the transcript.
  - Simultaneously captures your local microphone and attributes your voice to **You** while separating remote call participants. The microphone is read on its own (it never starts your speakers) and follows the system's default input, so a headset that connects mid-call is picked up.
  - Core Audio's real-time callbacks only copy samples into a lock-free ring; conversion, transcription and speaker work run on other queues, so slow work can't drop audio. Every buffer carries its capture time, and audio lost to a device switch or restart becomes silence of the same length, so the call and the microphone stay on one clock.
  - If call audio or the microphone stops arriving mid-recording, Meeting Pony says so and reconnects (recreating the tap, or moving to the current default input), and clears the notice once audio returns.
  - Imported files are read only as far ahead as transcription and the speaker model have got, so memory stays flat and long recordings keep their speakers apart from the first minute.
- **Real-Time On-Device Transcription & Live Translation (`SpeechAnalyzer` + `Translation`)**:
  - Supports all macOS on-device speech recognition languages (54 locales across `SpeechTranscriber` and `DictationTranscriber`, including Korean, Polish, Japanese, Chinese, Spanish, French, German, and more).
  - `DictationTranscriber` (its own analyzer) streams live words every ~0.25 s, ~0.1 s behind the speaker; `SpeechTranscriber` commits clean punctuated sentences ~1 s behind (automatically falling back to `DictationTranscriber` for locales it covers exclusively, such as Polish). After each committed sentence the dictation analyzer is re-aligned so live text never repeats committed text. If dictation stalls or falls half a second behind, `SpeechTranscriber`'s in-progress words fill in, so live text keeps streaming.
  - On-device **Live Translate to English** translates non-English live captions and finalized turns using Apple's `Translation` framework, with an **English Only** toggle in the language menu and transcript header (also applied to copy, export, Ask, and Summary).
  - Meters, clock and live captions live in small isolated observable objects (`LiveMeters`, `LiveCaptions`) updated at 20 Hz, so live updates never re-render the whole window.
- **Speaker Recognition (`VoiceDiarizer` + `SpeakerActivityStream`)**:
  - NVIDIA Nemotron 3 Diarization (CoreML via [FluidAudio](https://github.com/FluidInference/FluidAudio); ~190 MB downloaded once on first launch) reports who is speaking every 10 ms, ~1 s behind the audio, for up to 8 speakers per audio channel. Each committed sentence is attributed word by word and split where the speaker changes.
  - Measured on real meeting audio (AMI), share of transcribed speech credited to the wrong person: 2.9 % for a 4-person meeting (per-sentence voiceprints: ~30 %) and 5.2 % for an 8-person mix (Streaming Sortformer, limited to 4 speakers, put ~25 % of that speech on the wrong person).
  - Falls back to per-sentence WeSpeaker embeddings, then MFCC/pitch voiceprints, if the model can't be loaded.
  - One bubble per speaker turn: consecutive sentences from the same person merge, and their live words continue inside that bubble. Each new sentence starts in its own *Identifying speaker* row until the model has heard it, so a new person's first words never land in the previous speaker's bubble.
  - Mic echo gating: mic speech that overlaps voice on the system-audio channel is treated as your speakers being picked up, not a new person.
  - Click a speaker's name in the transcript to rename them or reassign that line.
  - **Remember this voice** saves a speaker profile on this Mac so Meeting Pony can recognize them in later calls, multi-speaker mic recordings, and imported audio.
- **Live & Recorded Q&A (`Ask`) and Summaries on demand (`MeetingSummarizer`)**:
  - Open the right-hand **Ask** panel during a live recording (or on any saved meeting) to query the transcript on-device — including live in-progress captions — with one-click prompts (*Catch me up*, *Action items so far*, *Decisions so far*, *Open questions*) or your own follow-up questions. For long calls, Meeting Pony retrieves the most relevant passages plus the latest turns in milliseconds.
  - Switch to the **Summary** tab to pick a template (Meeting notes, Action items only, Executive brief, Detailed minutes, Follow-up email) or choose **Custom** and write your own prompt, then press **Generate Summary** (⌘↩).
  - Runs 100% on-device with Apple Intelligence (`FoundationModels`) and streams responses live, with automatic recovery if non-English speaker names or mixed-language words trip Apple's language detector.

## Using It

1. Pick what to listen to from the toolbar menu (an app, all system audio, or the microphone; optionally include your mic).
2. Press **Record** (⌘R). Speakers and their words appear live, and you can query the call in real time from the **Ask** tab. Press **Stop** when done.
3. Ask follow-up questions or generate a structured recap from the **Summary** tab.

Meeting Pony remembers your source and microphone choices, and only you change them. An app you picked stays selected after it quits or restarts (it shows as *not running*), so a recording never widens to all system audio by itself. Every **Start Recording** command names what it will capture, such as *Zoom + My Mic*. **Also Transcribe My Microphone records your mic even when you’re muted in the call.** While a recording is starting, **Cancel** (⌘R) stops it before any audio is captured.

**File** menu: *Transcribe Audio File…* (⌘O) and *Run Demo Call*. Right-click a recording to rename it, copy/export Markdown, or delete it.

### Pausing and resuming

Click **Pause** in the toolbar or press **⇧⌘P**. Meeting Pony releases its microphone and system audio inputs and freezes the timer. Words captured before the pause can still finish transcribing. Choose **Resume** or press **⇧⌘P** again to continue the same recording with the same speakers. **Stop** (⌘R) also works while paused. The menu bar offers the same controls. Demos and imported files pause playback at the current position.

### Automatically recording Zoom calls

Turn on **Automatically Record Zoom Calls** in the audio source menu, **File** menu, or Meeting Pony’s menu bar menu. It starts off and remembers your choice. Leave Meeting Pony running and join computer audio in the Zoom desktop app. The app watches Zoom’s audio activity, so a call already in progress can also trigger recording when you enable the option. Browser calls and dial-in audio require manual recording.

Automatic recordings capture Zoom audio only by default. Enable **Include My Mic in Zoom Recordings** before the call to include your voice. **This captures your microphone even when you’re muted in Zoom.** Only record with permission. While automatic recording is on, Meeting Pony says so each time it launches.

Each detected call starts a new recording when Meeting Pony is idle. It stops a few seconds after Zoom disconnects its audio. You can pause or stop it yourself, and turning off automatic recording ends an automatic session. Manual recordings keep their own source and controls. Detection uses audio activity, so an audio test can look like a call and a long device disconnect can look like leaving one.

### Correcting a transcript

In **Recordings** or **Speakers**, click the words in a transcript bubble and edit them in place. Press **Return** or click **Save** to keep the correction. Press **Escape** or click **Cancel** to discard it. Use **⌘Z** to undo a saved edit.

During a call, you can correct the words already transcribed. Gray live captions become editable once they settle. New speech that arrives while you type stays in the transcript. Corrections apply to that line in both views, search, exports, and future answers and summaries. Correcting an original line discards its old English translation and translates the corrected line again. With **English Only** on, an edit changes the English translation and leaves the original line as it was. A summary generated before an edit is marked as such in the app and in exports; generate a new one to include the edits.

Exports and copied summaries keep the model’s formatting, but images, raw HTML and links are written as plain text, so another Markdown app won’t load anything from them. In the app, links in summaries and answers show their address and don’t open.

### Remembering speakers

1. During a recording or just after stopping, click a speaker above the transcript, or click their name on a line and choose **Rename or Remember Voice…**.
2. Enter their name, turn on **Remember this voice**, and choose **Save & Remember**. It is off by default, so **Save Name** changes the name in this recording only. A voiceprint is biometric data, so only save voices with permission. If you name someone early in a recording, Meeting Pony saves their voice after it hears a few seconds of clear speech. Entering a name that is already saved adds this sample to that profile.
3. In later meetings, clear matches get their saved names automatically. Click **Possibly …** to review a suggestion. **Confirm** applies the name and updates the voiceprint. **Wrong Speaker** restores the original label, and **Dismiss** clears a suggestion. You can also confirm a speaker against an existing profile manually.

The app needs a few seconds of clear speech and the on-device WeSpeaker model. **Mic = Only You** skips voice matching on that mic. Unsaved voiceprints stay in memory until the next recording, deletion of the recording, or app exit. Older transcripts have no audio to learn from. You can import the original audio again if you have it.

### Browsing a speaker’s history

Choose **Speakers** next to **Recordings** in the sidebar and select a saved speaker. Their words are grouped by meeting, newest first. Search for a phrase or meeting title, then click a timestamp to jump to the highlighted line in the full transcript. You can also click a linked speaker’s name in a transcript and choose **View Across Meetings**.

Older recordings may only have a name. When that name uniquely matches a saved speaker, the meeting shows **Name only**. Choose **Link Speaker** to confirm the connection or **Exclude** to leave those lines out. To link a different name in an archived recording, click the name and choose **Rename or Remember Voice…** → **Link to speaker history…**. Linking a recording leaves the transcript and voiceprint unchanged.

Use the **…** menu beside a speaker’s name in **Speakers** to rename, merge, or forget a profile. Renaming keeps the history together, merging combines histories, and forgetting removes the links. The original transcripts keep their names and text. Deleting a recording removes its lines from the history and leaves saved profiles available.

Saved names and numerical voiceprints stay on this Mac in `~/Library/Application Support/MeetingPony/voices/`. Profiles contain no audio. Meeting files use a profile ID to connect speakers across recordings. Voiceprints stay out of meeting files and exports.

## Build & Run

```bash
# Build, sign, and package build/MeetingPony.app
./scripts/bundle.sh

# Launch the macOS desktop app
open build/MeetingPony.app

# Or launch directly into the interactive 3-speaker live demo
open build/MeetingPony.app --args --auto-demo

# Run headless end-to-end verification (transcription + diarization + Apple Intelligence summary)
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
# Run profile tests, or also test two distinct recordings using the on-device models
./scripts/test.sh
MEETINGPONY_TEST_MODELS=1 ./scripts/test.sh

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

When listening to a live conference call for the first time, macOS will prompt for:
1. **System Audio Recording** (System Settings → Privacy & Security → Screen & System Audio Recording) — to capture audio from Zoom, Chrome/Google Meet, Teams, or Slack. Without `SIGN_IDENTITY`, builds are ad-hoc signed, so macOS may treat each rebuild as a new app and give it silence even though the old entry still looks allowed. If a recording warns that no call audio arrived, remove Meeting Pony from that list and allow it again.
2. **Microphone** — optional, to transcribe your own voice as **You**.
