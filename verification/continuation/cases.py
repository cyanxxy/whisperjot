"""Finite language of Gemini continuation replies and expected client results.

Google AI Studio Interactions API, checked 2026-12-26. Treat resumed text
as additional output. No assumption that the token changes on every round.
"""

from itertools import product
import json


def step(status, text="", token=None):
    # Exclude reasoning, non-text items and echoed input. Preserve order
    # across content items and across model_output steps.
    def item(word):
        return dict(type="text", text=word)

    steps = [
        dict(type="user_input", content=[item("echo")]),
        dict(type="model_output", content=[item(text[:1]), item(text[1:2])]),
        dict(type="thought", content=[item("thought")]),
        dict(type="model_output", content=[dict(type="image", data="AA=="), item(text[2:])]),
    ]
    reply = dict(status=status, steps=steps)
    if token is not None:
        reply["continuation_token"] = token
    return json.dumps(reply, separators=(",", ":"))


def trace(prefix, end):
    rounds, words = [], []
    token = None

    def send(body, status=200):
        request = dict(model="fixture", store=False,
                       input=[dict(type="audio", mime_type="audio/wav", data="AQIDBA==")],
                       generation_config=dict(transcription_config=dict(mode="smart", custom_vocabulary=["Spanner"])))
        if token is not None:
            request["continuation_token"] = token
        rounds.append(dict(request=request, status=status, body=body))

    for i, action in enumerate(prefix):
        next_token = "same/+==" if action == "R" else f' {i}/"\\+== '
        piece = {"R": "echo", "I": f"part{chr(97+i)}", "E": ""}[action]
        send(step("incomplete" if action == "I" else "requires_continuation", piece, next_token))
        if piece:
            words.append(piece)
        token = next_token

    # Specify the answer from the ordered list of accepted words, separately
    # from the machines' character-by-character boundary rules.
    expected = " ".join(words)
    verdict = "partial" if words else "error"
    if end in ("done", "empty", "punct", "space"):
        tail = dict(done="last", empty="", punct=".", space=" next")[end]
        send(step("completed", tail, "ignore"))
        expected = " ".join(words + [tail]) if end == "done" else expected + tail
        verdict = "complete"
    elif end in ("incomplete", "requires_continuation"):
        send(step(end, "last", "" if end == "incomplete" else None))
        expected, verdict = " ".join(words + ["last"]), "partial"
    elif end == "http":
        send("{}", 503)
    elif end == "parse":
        send("{")
    elif end == "shape":
        send('{"status":"completed"}')
    elif end != "cap":
        send(step(end.removeprefix("empty-")))
    return dict(name=prefix + "/" + end, rounds=rounds, text=expected, verdict=verdict)


def cases():
    endings = ("done", "empty", "punct", "space", "incomplete", "requires_continuation",
               "http", "parse", "shape", "failed", "cancelled", "in_progress", "requires_action", "unknown",
               "empty-incomplete", "empty-requires_continuation")
    for size in range(6):
        for prefix in product("RIE", repeat=size):
            for end in endings if size < 5 else ("cap",):
                yield trace("".join(prefix), end)


if __name__ == "__main__":
    for case in cases():
        print(json.dumps(case, separators=(",", ":")))
