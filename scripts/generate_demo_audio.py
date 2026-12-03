#!/usr/bin/env python3
"""Generate a realistic multi-speaker conference call WAV file for Meeting Pony live demo & testing."""
import os
import struct
import subprocess
import tempfile
import wave

OUT_PATH = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "Sources",
    "MeetingPony",
    "Resources",
    "demo_call.wav",
)

# 3 acoustically distinct speakers (voices chosen by measured speaker-embedding distance; Karen ~ Samantha) having a realistic Q4 launch conference call
TURNS = [
    (
        "Samantha",
        "178",
        "Good morning everyone, thanks for joining the Q4 mobile launch sync. "
        "Let us quickly review our rollout readiness and lock in our final action items before Friday.",
    ),
    (
        "Daniel",
        "172",
        "Morning! On the backend side, the new billing webhook pipeline passed load testing yesterday. "
        "I will finish the database migration script and deploy it to staging by Wednesday afternoon.",
    ),
    (
        "Flo",
        "175",
        "That is great news. From design and QA, we found one layout bug on the iPad checkout screen. "
        "I am going to send the updated Figma specs to Alex today, and then run a full regression sweep on Thursday.",
    ),
    (
        "Samantha",
        "178",
        "Awesome. We also decided to postpone the dark mode analytics chart until version two point one "
        "so we do not risk the Monday launch date. Can someone update the release notes?",
    ),
    (
        "Daniel",
        "172",
        "I can take that. I will draft the customer release notes and share them in Slack by Thursday morning for everyone to review.",
    ),
    (
        "Flo",
        "175",
        "And I will schedule the go-no-go check-in with marketing for Friday at two PM. "
        "Once staging is green, we are ready to ship.",
    ),
    (
        "Samantha",
        "178",
        "Perfect, thanks team! I will send out the launch calendar invite right after this call. Talk soon.",
    ),
]


def synth_turn(voice: str, rate: str, text: str, tmpdir: str, idx: int) -> bytes:
    aiff_path = os.path.join(tmpdir, f"turn_{idx}.aiff")
    wav_path = os.path.join(tmpdir, f"turn_{idx}.wav")
    subprocess.run(["say", "-v", voice, "-r", rate, "-o", aiff_path, text], check=True)
    subprocess.run(
        [
            "afconvert",
            "-f",
            "WAVE",
            "-d",
            "LEI16@16000",
            "-c",
            "1",
            aiff_path,
            wav_path,
        ],
        check=True,
    )
    with wave.open(wav_path, "rb") as w:
        assert w.getframerate() == 16000
        assert w.getnchannels() == 1
        assert w.getsampwidth() == 2
        return w.readframes(w.getnframes())


def main():
    os.makedirs(os.path.dirname(OUT_PATH), exist_ok=True)
    # 0.75s silence gap between speaker turns (realistic turn-taking pause)
    pause = b"\x00\x00" * int(16000 * 0.75)
    lead = b"\x00\x00" * int(16000 * 0.4)
    tail = b"\x00\x00" * int(16000 * 0.8)

    chunks = [lead]
    with tempfile.TemporaryDirectory() as tmpdir:
        for i, (voice, rate, text) in enumerate(TURNS):
            pcm = synth_turn(voice, rate, text, tmpdir, i)
            chunks.append(pcm)
            if i < len(TURNS) - 1:
                chunks.append(pause)
    chunks.append(tail)

    full_pcm = b"".join(chunks)
    with wave.open(OUT_PATH, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(16000)
        out.writeframes(full_pcm)

    duration = len(full_pcm) / (16000 * 2)
    print(f"Generated {OUT_PATH} ({duration:.1f}s, {len(full_pcm)} bytes)")


if __name__ == "__main__":
    main()
