<img src="assets/icon.svg" width="64" height="64" alt="">

# Meeting Pony

A native macOS desktop app (macOS 26+, Apple Silicon) that listens to conference calls (**Zoom, Google Meet, Microsoft Teams, Slack Huddles, FaceTime, Webex, Discord, or All System Audio**), transcribes conversations live on-device, recognizes speakers acoustically, and automatically generates a structured post-meeting summary with actionable items.

## Key Capabilities

- **Conference Call Audio Capture (`CoreAudioProcessTap` + `MicrophoneCapture`)**:
  - Uses macOS Core Audio Process Taps (`AudioHardwareCreateProcessTap` + `CATapDescription`) to capture system or per-app call audio directly — no Screen Recording permission or third-party virtual audio drivers (like BlackHole) required.
  - Simultaneously captures your local microphone and attributes your voice to **You** while separating remote call participants.
- **Real-Time On-Device Transcription (`SpeechAnalyzer`)**:
  - `DictationTranscriber` (its own analyzer) streams live words every ~0.25 s, ~0.1 s behind the speaker; `SpeechTranscriber` commits clean punctuated sentences ~1 s behind. After each committed sentence the dictation analyzer is re-aligned so live text never repeats committed text.
  - Meters, clock and live captions live in small isolated observable objects (`LiveMeters`, `LiveCaptions`) updated at 20 Hz, so live updates never re-render the whole window.
- **Speaker Recognition (`VoiceDiarizer` + `SpeakerActivityStream`)**:
  - NVIDIA Nemotron 3 Diarization (CoreML via [FluidAudio](https://github.com/FluidInference/FluidAudio); ~190 MB downloaded once on first launch) reports who is speaking every 10 ms, ~1 s behind the audio, for up to 8 speakers per audio channel. Each committed sentence is attributed word by word and split where the speaker changes.
  - Measured on real meeting audio (AMI), share of transcribed speech credited to the wrong person: 2.9 % for a 4-person meeting (per-sentence voiceprints: ~30 %) and 5.2 % for an 8-person mix (Streaming Sortformer, limited to 4 speakers, put ~25 % of that speech on the wrong person).
  - Falls back to per-sentence WeSpeaker embeddings, then MFCC/pitch voiceprints, if the model can't be loaded.
  - One bubble per speaker turn: consecutive sentences from the same person merge, and their live words continue inside that bubble.
  - Mic echo gating: mic speech that overlaps voice on the system-audio channel is treated as your speakers being picked up, not a new person.
  - Click any speaker badge to rename them (retroactively updating the transcript and matching action items) or reassign any individual turn.
- **Post-Meeting Summary & Action Items (`MeetingSummarizer`)**:
  - Powered by macOS 26 on-device **Apple Intelligence (`FoundationModels` / `SystemLanguageModel`)** with grammar-constrained `DynamicGenerationSchema`, producing an executive summary, key decisions, discussion topics, open questions, and an interactive action-item checklist with assignees, due dates, and priorities.
  - Includes a deterministic on-device `NaturalLanguage` fallback when Apple Intelligence is unavailable.
- **Built-In Live 3-Speaker Demo & Audio Import**:
  - Click **Run Live Demo Call** to stream a bundled 3-speaker conference call (`demo_call.wav`) live through the full transcription, speaker diarization, and summarization pipeline.
  - Import any `.wav`, `.m4a`, `.mp3`, or `.aiff` call recording, or export any meeting to Markdown.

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

### Diagnostics

```bash
BIN=build/MeetingPony.app/Contents/MacOS/MeetingPony
# Stream a WAV at 1x and log when each live/final update arrives vs. audio position
$BIN --latency-probe call.wav app          # modes: app | dictation | speech
# Transcribe + diarize a WAV as fast as possible and print speaker per sentence
$BIN --latency-probe call.wav diarize
# Run a FluidAudio diarizer over a WAV and print `SEG start end speaker` lines (score against an RTTM)
$BIN --diarize-eval meeting.wav nemotron-fast   # nemotron-fast | nemotron-low | sortformer | lseend-dihard3 | lseend-ami | offline (EVAL_ARGMAX=1: label every active frame)
# Pairwise speaker-embedding similarity between 16 kHz mono WAVs
$BIN --embed-matrix a.wav b.wav c.wav
# Log UI apply delays and main-thread stalls while the app runs
MEETINGPONY_PERF_LOG=/tmp/perf.log MEETINGPONY_DEMO_SPEED=1 $BIN --auto-demo
# ...and capture a main-thread stack whenever the UI is blocked for more than 300 ms
MEETINGPONY_STALL_SAMPLE_DIR=/tmp/stalls MEETINGPONY_PERF_LOG=/tmp/perf.log $BIN --auto-demo
```

## macOS Permissions

When listening to a live conference call for the first time, macOS will prompt for:
1. **System Audio Recording** (System Settings → Privacy & Security → Screen & System Audio Recording) — to capture audio from Zoom, Chrome/Google Meet, Teams, or Slack.
2. **Microphone** — optional, to transcribe your own voice as **You**.
