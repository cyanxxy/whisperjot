"""Small synthetic GGUF containers, never handed to a decoder.

Layout from ggml/include/gguf.h in transcribe.cpp af4ea6d, reviewed
2026-12-26. One aligned F32 tensor with a synthetic payload.
"""

from itertools import combinations, product
import json
from pathlib import Path
import struct
import sys

FAMILIES = ("parakeet", "whisper", "qwen3_asr", "cohere_asr", "sensevoice", "gigaam", "granite_speech5_ctc")
WIDTHS = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8}


def text(value):
    data = value.encode("utf-8")
    return struct.pack("<Q", len(data)) + data


def strings(words):
    return struct.pack("<IQ", 8, len(words)) + b"".join(map(text, words))


def container(version, family, variant, size=128):
    name = [None, "Café 東京", "Guide " + "👩‍💻" * 60][variant]
    languages = [[], ["en", "ja"], ["fa", "nl", "fr"]][variant]
    metadata = [("general.architecture", 8, text(family)), ("general.license", 8, text("fixture")),
                ("general.languages", 9, strings(languages)), ("tokenizer.fixture", 9, strings(["", "one", ""]))]
    if name:
        metadata.append(("general.name", 8, text(name)))
    for kind, width in WIDTHS.items():
        metadata.append((f"test.scalar{kind}", kind, bytes(width)))
        metadata.append((f"test.list{kind}", 9, struct.pack("<IQ", kind, variant) + bytes(width * variant)))
    # Exercise skips before required values and after them.
    if variant != 1:
        metadata.reverse()
    data = struct.pack("<4sIQQ", b"GGUF", version, 1, len(metadata))
    for key, kind, value in metadata:
        data += text(key) + struct.pack("<I", kind) + value
    end = len(data)
    descriptor = text("fixture.weight") + struct.pack("<IQIQ", 1, size // 4, 0, 0)
    data += descriptor
    info = dict(version=version, family=family, name=name, languages=languages,
                metadata=end, descriptor=len(data), importing=family != FAMILIES[-1])
    return info, data + bytes(-len(data) % 32) + bytes(size)


def orders():
    # One duplicate import (check, place if absent, publish metadata)
    # interleaved with removal of the file and then the manifest.
    for positions in combinations(range(5), 2):
        add, remove = iter("CPM"), iter("XY")
        events = "".join(next(remove if i in positions else add) for i in range(5))
        file = manifest = True
        for event in events:
            if event == "X":
                file = False
            elif event == "Y":
                manifest = False
            elif event == "C":
                replace = not file
            elif event == "P" and replace:
                file = True
            elif event == "M":
                manifest = True
        yield f"{events} {int(file)}{int(manifest)}"


def generate(root):
    root.mkdir(exist_ok=True)
    (root / "orders.txt").write_text("\n".join(orders()), encoding="utf-8")
    records = []
    for version, family, variant in product((2, 3), FAMILIES, range(3)):
        info, data = container(version, family, variant)
        file = f"{family}-{version}-{variant}.gguf"
        info["file"] = file
        info["display"] = [file[:-5], info["name"], "Guide " + "👩‍💻" * 58][variant]
        records.append(info)
        (root / file).write_bytes(data)
    (root / "rows.json").write_text(json.dumps(records, ensure_ascii=False), encoding="utf-8")
    _, large = container(3, "whisper", 0, 2 * 1024 * 1024)
    (root / "large.gguf").write_bytes(large)
    print(f"GGUF: {len(records)} headers, {sum(r['importing'] for r in records)} importable, {len(large)}-byte copy")


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
