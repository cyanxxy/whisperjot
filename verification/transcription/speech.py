# Copyright 2026 Mansour Damanpak. Licensed under Apache-2.0.
"""Repeat a synthetic ten-minute recording through the pinned C decoder."""

import hashlib
import json
import struct
import wave
from pathlib import Path
import subprocess
import sys

PHRASE = "Please bring the green notebook to our meeting on Friday morning."
# The local Samantha voice can change with macOS. Reject different audio
# before interpreting a change in decoder output as a regression.
PCM_HASH = "dc9befc566ea526e7fb95fa876fbe5fe50c43c3167e9311e5b34b2eac6afb8ad"


def make_input(work):
    subprocess.run(["say", "-v", "Samantha", "-o", "clip.aiff", PHRASE], cwd=work, check=True)
    subprocess.run(["afconvert", "-d", "LEF32@16000", "-f", "WAVE", "-c", "1",
                    "clip.aiff", "clip.wav"], cwd=work, check=True)
    wav = (work / "clip.wav").read_bytes()
    start = wav.index(b"data") + 8
    clip = wav[start:start + int.from_bytes(wav[start - 4:start], "little")]
    if hashlib.sha256(clip).hexdigest() != PCM_HASH:
        raise SystemExit("Different speech fixture. Cannot compare the decoder on this Mac.")
    # The last word reaches the end of the input without added silence.
    second = 16000 * 4
    with (work / "ten-minutes.pcm").open("wb") as audio:
        for offset in (0, 63 * second, 539 * second, 600 * second - len(clip)):
            audio.seek(offset)
            audio.write(clip)

    # Convert the short utterance once, then place the exact PCM16 samples
    # at the same four positions for the Mac capture reader.
    samples = [max(-32768, min(32767, round(x * 32768))) for x, in struct.iter_unpack("<f", clip)]
    pcm = struct.pack(f"<{len(samples)}h", *samples)
    track = bytearray(600 * 16000 * 2)
    for offset in (0, 63 * 32000, 539 * 32000, len(track) - len(pcm)):
        track[offset:offset + len(pcm)] = pcm
    with wave.open(str(work / "ten-minutes.wav"), "wb") as file:
        file.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        file.writeframes(track)
    subprocess.run(["afconvert", "-f", "caff", "-d", "LEI16", "ten-minutes.wav", "ten-minutes.caf"],
                   cwd=work, check=True)


def decode(work):
    with (work / "ten-minutes.pcm").open("rb") as audio:
        return subprocess.check_output(["./probe", "--speech"], cwd=work, stdin=audio, timeout=120)


def main(work):
    make_input(work)
    result = decode(work)
    if result != decode(work):
        raise SystemExit("Two runs with the same input and chunk size produced different native output.")
    before, after = result.decode("utf-8").split("finish\n")
    for section, count in [(before, 3), (after, 1)]:
        words = [word for line in section.splitlines() for word in json.loads(line)]
        text = "".join(("" if word.get("join") else " ") + word["text"] for word in words).strip()
        if text != " ".join([PHRASE] * count):
            raise SystemExit(f"Expected {count} complete utterances, received {text!r}")
    print("PASS two identical ten-minute decodes, three utterances before finish and one after")


if __name__ == "__main__":
    main(Path(sys.argv[1]).resolve())
