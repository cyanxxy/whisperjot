"""Generate expected Gemini uploads for a one-second dictation and two probes.

Google AI Studio Transcribe, Interactions and API errors, checked 2026-12-26.
A request can drop a refused hint only when that hint was actually present.
"""

import json
from itertools import product


def response(status, text="", token=None):
    value = dict(status=status, steps=[dict(type="model_output", content=[dict(type="text", text=text)])])
    if token:
        value["continuation_token"] = token
    return json.dumps(value, separators=(",", ":"))


def failure(code, wait=False):
    error = dict(code=code, message=code)
    if wait:
        error["details"] = [dict(retryDelay="0s")]
    return json.dumps(dict(error=error), separators=(",", ":"))


replies = {
    "ok": (200, response("completed", "heard")),
    "partial": (200, response("incomplete", "heard")),
    "empty": (200, response("completed")),
    "auth": (401, failure("authentication")),
    "bad": (400, failure("invalid_request")),
    "network": (503, failure("service_unavailable")),
    "media": (415, failure("unsupported_media_type")),
    "quota": (429, failure("quota_exceeded", True)),
    "wait": (429, failure("rate_limit_exceeded", True)),
}


def configs(smart, locales, own, screen):
    # Ordered set of distinct requests. A vocabulary-only retry can add
    # languages back because it is a fresh attempt with different terms.
    options = [own + screen, own, []]
    languages = [locales, []] if not smart else [[]]
    result = []
    for terms, codes in product(options, languages):
        config = {}
        if smart:
            config["mode"] = "smart"
        if codes:
            config["language_codes"] = codes
        if terms:
            config["custom_vocabulary"] = terms
        if config not in result:
            result.append(config)
    return result


def exchange(config, answer, token=""):
    status, body = replies[answer]
    return dict(config=config, token=token, status=status, body=body)


def stage(path, position, answer):
    return [exchange(config, "bad") for config in path[:position]] + [exchange(path[position], answer)]


def worst(path):
    # The first pass exhausts a transient retry. The second hears
    # nothing. The third returns words. Resume only empty prefixes so
    # the client cannot salvage an earlier answer on error.
    rounds = []
    for last in ("network", "empty", "ok"):
        for i, config in enumerate(path):
            token = ""
            for n in range(5):
                rounds.append(exchange(config, "wait", token))
                reply = exchange(config, last if i == len(path) - 1 else "bad", token)
                if n < 4:
                    token = f"step-{n}"
                    reply.update(status=200, body=response("requires_continuation", token=token))
                rounds.append(reply)
    return rounds


def build(group, smart, codes, own, screen, locales, rounds, result, blocked):
    # Keep the second dictation's screen term different, then edit the
    # Dictionary itself. Suppression belongs to the old snapshot.
    next_terms = [] if blocked else own + ["Later"]
    follow = [configs(smart, locales, terms, [])[0] for terms in (next_terms, ["Edited", "Later"])]
    return dict(group=group, smart=smart, codes=codes, own=own, screen=screen, rounds=rounds,
                result=result, follow=follow, ok=replies["ok"][1])


def cases():
    serial = 0
    for smart, hinted, dictionary, window in product([False, True], repeat=4):
        codes, locales = (["en", "fa"], ["en-US", "fa-IR"]) if hinted else ([], [])
        screen = ["Window"] if window else []
        # Construct independent paths for primary and empty-answer retry.
        # Each possible position can be where the first non-refusal arrives.
        count = (1 + dictionary + window) * (1 + (hinted and not smart))
        second = (1 + dictionary + window) * (1 + hinted)
        for retry in [False, True]:
            for i, j in product(range(count), range(second if retry else 1)):
                for result in ["ok", "partial", "auth", "bad"]:
                    if result == "bad" and (j if retry else i) + 1 != (second if retry else count):
                        continue
                    serial += 1
                    own = [f"Term{serial}"] if dictionary else []
                    first = configs(smart, locales, own, screen)
                    again = configs(smart and not hinted, locales, own, screen)
                    assert len(first) == count and len(again) == second
                    rounds = stage(first, i, "empty" if retry else result)
                    blocked = retry and "custom_vocabulary" not in first[i]
                    if retry:
                        rounds += stage(again, j, result)
                    if result in ("ok", "partial") and "custom_vocabulary" not in rounds[-1]["config"]:
                        blocked = True
                    yield build("fallback", smart, codes, own, screen, locales, rounds, result, dictionary and blocked)

    for mask in range(1, 16):
        codes = [code for i, code in enumerate(["cy", "si", "ta", "ur"]) if mask & (1 << i)]
        yield build("locale", False, codes, [], [], [], [exchange({}, "bad")], "bad", False)
        config = dict(mode="smart")
        yield build("mode", True, codes, [], [], [], [exchange(config, "empty"), exchange(config, "ok")], "ok", False)

    for group in ("media", "quota", "bound"):
        own, screen = [group.capitalize()], ["Window"]
        path = configs(False, ["en-US"], own, screen)
        rounds = worst(path) if group == "bound" else [exchange(path[0], group)]
        yield build(group, False, ["en"], own, screen, ["en-US"], rounds,
                    {"bound": "ok", "media": "bad", "quota": "quota"}[group], group == "bound")


if __name__ == "__main__":
    for case in cases():
        print(json.dumps(case, separators=(",", ":")))
