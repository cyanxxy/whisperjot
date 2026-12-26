"""Finite response and retry model for buffered, unhinted cloud dictations."""

from collections import Counter
from itertools import product
import json

from verification.replies.cases import replies, sessions


def classify(provider, payload):
    """Independent whole-document reader. Empty text is distinct from invalid."""
    try:
        root = json.loads(payload)
    except json.JSONDecodeError:
        return "network", ""
    if not isinstance(root, dict):
        return "network", ""
    if provider == "microsoft":
        phrases = root.get("combinedPhrases")
        if not isinstance(phrases, list):
            return "network", ""
        if any(not isinstance(p, dict) or not isinstance(p.get("text"), str) for p in phrases):
            return "network", ""
        return "ok", " ".join(p["text"] for p in phrases)
    text = root.get("transcript" if provider == "meta" else "text")
    return ("ok", text) if isinstance(text, str) else ("network", "")


def run(answers, long_enough, permissive=()):
    # One initial attempt. A transient exception buys one silent retry.
    # A successful empty primary can lead to one independent second chance.
    def decode(index):
        answer = answers[index]
        if answer == "missing":
            return "empty" if answer in permissive else "network"
        if answer in ("prefix", "mixed"):
            return "fragment" if answer in permissive else "network"
        if answer == "media":
            return "network" if answer in permissive else "bad_request"
        return answer

    index = 0
    heard = decode(index)
    if heard == "network":
        index += 1
        heard = decode(index)
    if heard == "empty" and long_enough:
        index += 1
        heard = decode(index)
    if heard == "empty" and not long_enough:
        heard = "discard"
    return index + 1, heard


def fixtures():
    counts = Counter()
    for provider, group, status, payload, kind, expected in replies():
        if status != 200:
            continue
        if classify(provider, payload) != (kind, expected):
            raise AssertionError((provider, group, payload))
        counts[group] += 1
    # The script declarations must agree with the state machine even
    # if the first body parses to a usable prefix on one platform.
    for provider, name, frames, script, result in sessions():
        answers = []
        for status, payload in script:
            if status == 200:
                kind, text = classify(provider, payload)
                answers.append(kind if kind != "ok" else "insert" if text.strip() else "empty")
            else:
                answers.append({400: "bad_request", 401: "auth", 404: "model", 415: "media",
                                422: "media", 429: "rate_limit", 503: "network"}[status])
        if run(answers, frames >= 9600) != (len(script), result):
            raise AssertionError((provider, name, answers))
    print(f"PASS vendor oracle: {sum(counts.values())} HTTP 200 cases, 88 session scripts")


def main():
    fixtures()
    alphabet = ("insert", "empty", "network", "auth", "bad_request", "missing", "mixed", "prefix", "media")
    counts = Counter()
    first = {}
    total = 0
    variants = {"phrase": ("missing", "mixed"), "trailing": ("prefix",), "media": ("media",)}
    for duration, script in product((False, True), product(alphabet, repeat=3)):
        reference = run(script, duration)
        calls, terminal = reference
        if not 1 <= calls <= 3 or (terminal == "insert" and script[calls - 1] != "insert"):
            raise AssertionError((script, reference))
        if calls == 3 and (not duration or script[1] != "empty"):
            raise AssertionError(f"unjustified third request {script}")
        for name, changes in variants.items():
            altered = run(script, duration, changes)
            if altered != reference:
                counts[name] += 1
                first.setdefault(name, (script, duration, reference, altered))
        total += 1
    for name in variants:
        if not counts[name]:
            raise AssertionError(f"missing counterexample for {name}")
        print(f"PASS vendor control: {name} changed {counts[name]}/{total} traces, first {first[name]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
