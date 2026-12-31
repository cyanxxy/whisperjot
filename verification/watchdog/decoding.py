"""One recorded clip, the audio delivered to Parakeet, and its window receipts.

Assume one receipt per successful center and no duplicate producer. Source
verification pins those two assumptions. The independent observer tracks
which original samples were in the successful center portions, excluding
overlapping left and right context.
"""

from hashlib import sha256
from itertools import product
from pathlib import Path
import sys


def cases():
    for recorded in range(1, 5):
        for stop in range(recorded + 1):
            for valid in product((False, True), repeat=stop):
                for decoded in product((False, True), repeat=stop):
                    yield recorded, stop, valid, decoded


def main():
    clean = histories = 0
    controls = set()
    for recorded, stop, valid, decoded in cases():
        for width in (1, 2, 4):
            expected = 0 if not stop else 1 + (stop - 1) // width
            converted = [i for i in range(stop) if valid[i]]
            windows = [converted[i:i + width] for i in range(0, len(converted), width)]
            heard = set()
            count = 0
            for index, window in enumerate(windows):
                if decoded[index]:
                    heard.update(window)
                    count += 1
            byte_match = stop == recorded
            complete = heard == set(range(recorded))
            for cancelled in (False, True):
                histories += 1
                accepted = byte_match and all(valid) and count == expected and not cancelled
                if accepted != (complete and not cancelled):
                    raise AssertionError((recorded, stop, valid, decoded, width, cancelled, heard))
                clean += accepted
                if byte_match and all(valid) and count and not complete:
                    controls.add("byte match despite a missing window")
                if byte_match and count == expected and not complete:
                    controls.add("sub-chunk conversion loss")
                if not byte_match and count == expected and count:
                    controls.add("reader ended early")
                if cancelled and complete:
                    controls.add("cancel after last update")
                if accepted and count - 1 != expected:
                    controls.add("return before draining buffered updates")
    if len(controls) != 5:
        raise AssertionError(controls)
    print(f"PASS local decoding: {histories} histories, {clean} accepted")
    for reason in sorted(controls):
        print(f"PASS control: {reason}")
    return 0


def source():
    # FluidAudio 0.18.5, 84f3724, read 2026-12-31. The private loop
    # (increment by chunk, flush the last center) and the nonthrowing
    # direct Float32 copy are part of the proof. Fail even for an edit
    # outside a textual anchor so dependency upgrades require a review.
    core = Path(__file__).resolve().parents[2] / "macos/JotCore"
    upstream = core / ".build/checkouts/FluidAudio/Sources/FluidAudio"
    expected = {
        "Shared/AudioConverter.swift": "1b257f451e88cac51a6f0ac303d57a61783f0f28af994aa797d2659f3d0f991e",
        "ASR/Parakeet/SlidingWindow/SlidingWindowAsrManager.swift":
            "f3d2636d32b41f77c4020d541aedf8969dd64d1aac95c107d4acc1d3c1304490",
    }
    for path, digest in expected.items():
        if sha256((upstream / path).read_bytes()).hexdigest() != digest:
            raise SystemExit(f"Review window publication and audio conversion in {path}")
    clip = (core / "Sources/TranscriptionClient/Engines/ParakeetWindowedClip.swift").read_text()
    required = ("SlidingWindowAsrConfig.default.chunkSeconds * 16_000",
                "standardFormatWithSampleRate: 16_000, channels: 1",
                "format.commonFormat == .pcmFormatFloat32, !format.isInterleaved",
                "AVAudioFrameCount(exactly: samples.count)",
                "channel[0].update(from: samples, count: samples.count)",
                "let completed = await counter.value")
    if any(item not in clip for item in required) or ".tokenUpdates" in clip:
        raise SystemExit("Review the Mac decoder against the coverage assumptions")
    print("PASS FluidAudio 0.18.5 direct conversion and window publication source")


if __name__ == "__main__":
    if sys.argv[1:] == ["--source"]:
        source()
    else:
        raise SystemExit(main())
