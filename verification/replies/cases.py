"""Generate provider reply contracts and complete dictation scripts without network access."""

import base64
import itertools
import json
from pathlib import Path
import sys

SERVICES = ("openAI", "openRouter", "elevenLabs", "xai", "meta", "microsoft")


def encode(value):
    return base64.b64encode(value.encode("utf-8")).decode("ascii") or "-"


def compact(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def body(service, words):
    if service == "microsoft":
        return compact({"combinedPhrases": [{"text": words}]})
    return compact({"transcript" if service == "meta" else "text": words})


def failure(service, status):
    if status == 403 and service == "openRouter":
        return "model"
    if status in (401, 403):
        return "auth"
    if status == 402 and service in ("openRouter", "elevenLabs", "meta"):
        return "quota"
    if status == 404:
        return "model"
    if status == 429:
        return "rate_limit"
    if status in (400, 413, 415, 422) or (status == 406 and service == "meta"):
        return "bad_request"
    return "network"


def replies():
    for vendor in SERVICES:
        good = body(vendor, "words")
        for value in ("", " ", "words", "  words  ", 'two "lines"\nnow', "Ñ", "آب", "中文", "👋🏾"):
            for extra in ("", " \t\r\n"):
                yield vendor, "valid", 200, body(vendor, value) + extra, "ok", value
        for offset in range(len(good)):
            yield vendor, "cut", 200, good[:offset], "network", ""
        key = {"microsoft": "combinedPhrases", "meta": "transcript"}.get(vendor, "text")
        variants = [None, 42, False, {}, ["words"]]
        for value in [None, 5, "words", {}, [], {"note": "absent"}] + [{key: v} for v in variants]:
            yield vendor, "shape", 200, compact(value), "network", ""
        for suffix in ("{}", " true", " extra", "\n" + body(vendor, "more words"), "\n{", "[]"):
            yield vendor, "tail", 200, good + suffix, "network", ""
        for status in range(400, 600):
            for payload in ("{}", good):
                yield vendor, "status", status, payload, failure(vendor, status), ""
    # No phrases is a valid silent answer. A malformed entry cannot
    # justify inserting a prefix, a suffix, or treating speech as absent.
    alphabet = ({"text": "first"}, {"text": "second"}, {"text": ""}, {}, {"text": None}, {"text": 12}, None)
    for count in range(4):
        for phrases in itertools.product(alphabet, repeat=count):
            complete = all(isinstance(p, dict) and isinstance(p.get("text"), str) for p in phrases)
            expected = " ".join(p["text"] for p in phrases) if complete else ""
            yield "microsoft", "phrases", 200, compact({"combinedPhrases": phrases}), "ok" if complete else "network", expected


def sessions():
    for vendor in SERVICES:
        good = body(vendor, "  complete words  ")
        empty = body(vendor, " ")
        prefix = body(vendor, "first") + "\n" + body(vendor, "second")
        for label, sequence, result in [
            ("valid", [(200, good)], "insert"),
            ("empty", [(200, empty), (200, good)], "insert"),
            ("outage", [(503, "{}"), (200, good)], "insert"),
            ("missing", [(200, "{}"), (200, "{}")], "network"),
            ("tail-valid", [(200, prefix), (200, good)], "insert"),
            ("tail-repeat", [(200, prefix), (200, prefix)], "network"),
        ]:
            yield vendor, label, 16000, sequence, result
        for status in (400, 401, 404, 415, 422, 429):
            yield vendor, str(status), 16000, [(status, good)], failure(vendor, status)
    for label, parts in [
        ("missing-text", [{}]),
        ("wrong-type", [{"text": 0}]),
        ("lost-middle", [{"text": "first"}, {}, {"text": "last"}]),
        ("lost-end", [{"text": "first"}, {"text": None}]),
    ]:
        broken = compact({"combinedPhrases": parts})
        for frames, second in itertools.product((8000, 16000), (False, True)):
            other = body("microsoft", "complete words") if second else broken
            yield "microsoft", label, frames, [(200, broken), (200, other)], "insert" if second else "network"


def generate(root):
    root.mkdir(exist_ok=True, parents=True)
    with (root / "parse.tsv").open("w", encoding="utf-8") as file:
        for provider, group, status, payload, kind, expected in replies():
            print(provider, group, status, encode(payload), kind, encode(expected), sep="\t", file=file)
    with (root / "sessions.tsv").open("w", encoding="utf-8") as file:
        for provider, name, frames, sequence, result in sessions():
            script = ",".join(f"{status}:{encode(data)}" for status, data in sequence)
            if name in ("415", "422"):
                group = "media"
            elif name.startswith("tail-"):
                group = "tail"
            elif name in ("missing-text", "wrong-type", "lost-middle", "lost-end"):
                group = "phrases"
            else:
                group = "controls"
            print(provider, name, frames, script, result, group, sep="\t", file=file)


if __name__ == "__main__":
    generate(Path(sys.argv[1]))
