"""Generate independent expectations shared by Lean and the Swift Mac probes."""

from itertools import product


def flag(value):
    return "true" if value else "false"


# Synthetic provider IDs. Only the first service is selected.
PROVIDERS = {"gemini": 0, "openAI": 1, "future": 2, "legacy": None}


def provider(name):
    value = PROVIDERS[name]
    return "none" if value is None else f"some {value}"


def recovery(examples):
    # The third recording is always eligible. It should never inherit a
    # consumed slot, even if the consuming row made no request.
    kinds = ("ready", "live", "cancelled", "missingPermit", "revoked", "invalidPermit",
             "stored", "noAudio", "different", "unknown", "legacy")
    for first, second in product(kinds, repeat=2):
        kinds_in_order = [first, second, "ready"]
        models, expected, rows = [], [], []
        slot = True
        for index, kind in enumerate(kinds_in_order):
            saved = {"legacy": "legacy", "unknown": "future", "different": "openAI"}.get(kind, "gemini")
            permit = {"legacy": None, "missingPermit": None, "revoked": [], "invalidPermit": [1, 0]}.get(kind, [1])
            file = "none" if permit is None else f"(some {permit})"
            admitted = f"Recovery.admitted {flag(kind != 'legacy')} {file}"
            fresh, active = kind != "live", kind != "cancelled"
            words, audio = kind == "stored", kind != "noAudio"
            models.append(f"⟨{index}, {flag(fresh)}, {flag(active)}, {admitted}, true, "
                          f"{flag(words)}, {flag(audio)}, {provider(saved)}⟩")
            if kind in ("missingPermit", "revoked", "invalidPermit", "cancelled"):
                status = "cancelled"
            elif kind == "live":
                status = "recorded"
            else:
                if slot and kind in ("ready", "legacy"):
                    expected.append(index)
                status = ("recovered" if words or index in expected else
                          "failed" if not audio else "queuedForRetry")
                slot = False
            rows.append(dict(kind=kind, saved=saved, permit=permit, status=status))
        examples.add(f"example : Recovery.uploads 0 true [{', '.join(models)}] = {expected} := rfl")
        yield dict(rows=rows, expected=expected)


def drain(examples):
    triggers = ("launch", "networkRestored", "apiKeyChanged", "transcriptionConfigChanged")
    codes = ("queued", "manual", "auth", "model", "quota", "timeout", "local_model", "bad_request")
    conditions = ("ready", "aged", "spent", "stored", "missing", "switched", "unknown", "legacy")
    for trigger, code, condition in product(triggers, codes, conditions):
        allowed = code in ("queued", "timeout", "local_model")
        if code in ("auth", "quota"):
            allowed = trigger in ("launch", "apiKeyChanged")
        if code == "model":
            allowed = trigger in ("apiKeyChanged", "transcriptionConfigChanged")
        attempts = 5 if condition == "spent" else 4
        age = 86400 if condition == "aged" else 86399
        saved = {"switched": "openAI", "unknown": "future", "legacy": "legacy"}.get(condition, "gemini")
        words, audio = condition == "stored", condition not in ("missing", "stored")
        action = "skip"
        if allowed and attempts < 5:
            if words:
                action = "surface"
            elif not audio:
                action = "missing"
            elif saved in ("legacy", "gemini"):
                action = "exhausted" if age == 86400 else "send"
        status = {"queued": ".queued", "manual": ".manual", "bad_request": ".failed .other"}.get(code, f".failed .{code}")
        row = f"⟨{status}, true, {attempts}, {age}, {flag(words)}, {flag(audio)}, {provider(saved)}⟩"
        examples.add(f"example : Drain.decideRow .{trigger} false 0 {row} = .{action} := rfl")
        yield dict(trigger=trigger, code=code, saved=saved, attempts=attempts, age=age,
                   words=words, audio=audio, action=action)


def retention(examples):
    # Keep one identifier for each string. The stored copy can differ
    # from the proposed transcript in only one field at a time.
    for days, words, short, silent, change in product(
            (-1, 0, 1), (False, True), (False, True), (False, True),
            ("same", "id", "raw", "clean", "partial", "silent", "missing")):
        raw = "some 1" if words else "none"
        memory = f"⟨0, {raw}, some 2, {flag(short)}, {flag(silent)}⟩"
        saved = f"⟨{int(change == 'id')}, {'some 3' if change == 'raw' else raw}, " \
                f"some {4 if change == 'clean' else 2}, {flag(short ^ (change == 'partial'))}, " \
                f"{flag(silent ^ (change == 'silent'))}⟩"
        disk = "none" if change == "missing" else f"(some {saved})"
        purge = (days < 0 and change in ("same", "partial", "silent") and
                 ((words and not short and change != "partial") or (not words and silent and change != "silent")))
        examples.add(f"example : Retention.immediate ({days}) {memory} {disk} = {flag(purge)} := rfl")
        yield dict(days=days, words=words, short=short, silent=silent, change=change, purge=purge)


def streams(examples):
    # Suspend after draining two packets. While they are still in flight
    # append two more, then let the sender accept any prefix of its batch.
    lengths = (2, 16000, 32000, 32002)
    for a, b, take in product(lengths, lengths, range(3)):
        sizes = [8, 24, a, b]
        retained = []
        available = 32000
        for index in (3, 2):
            available -= sizes[index]
            if available < 0:
                break
            retained.insert(0, index)
        dropped = 2 - len(retained)
        sent = list(range(take)) + retained
        accepted = sum(sizes[i] for i in sent)
        inputs = [f".append ⟨{i}, {n - 1}⟩" for i, n in enumerate(sizes)]
        trace = inputs[:2] + [".drain"] + inputs[2:] + [".accept"] * take
        trace += ([".fail"] if take < 2 else []) + [".drain"] + [".accept"] * len(retained)
        lost = sum(sizes[2:]) - sum(sizes[i] for i in retained)
        examples.add("example : let xs : List Stream.Event := [" + ", ".join(trace) + "]; "
                     "let s := xs.foldl (Stream.step 32000) {}; "
                     "(s.sent.map Stream.Packet.id, Stream.bytes s.sent, s.evicted, s.failed) = "
                     f"({sent}, {accepted}, {lost}, {sum(sizes[take:2])}) := rfl")
        yield dict(sizes=sizes, take=take, retained=retained, accepted=accepted, dropped=dropped)


# Outcome, modeled meaning, independent phrase required, duration.
NOTICES = (
    ("recovered", "saved", "new text is in History", 3),
    ("recoveredPartly", "incomplete", "words may still be missing", 4),
    ("queuedForNetwork", "automatic", "retry automatically", 4),
    ("waitingForOriginalService", "switchBack", "original service", 5),
    ("manualRetryRequired", "manualOnly", "Try again in History", 4),
    ("detailsUnavailable", "unavailable", "Recording details unavailable", 4),
    ("offline", "offline", "text is unchanged", 4),
    ("blocked", None, None, 0), ("deleted", None, None, 0),
    ("failed", "failed", "row has the details", 3),
    ("failedKeptText", "original", "original text is unchanged", 3),
    ("saveFailed", "unsaved", "Couldn't save the retry", 3),
    ("keptCorrection", "correction", "Kept your fix", 3),
    ("audioGone true", "onlyText", "your text is unchanged", 4),
    ("audioGone false", "noRecording", "check the recording in History", 4),
    ("busy", "busy", "Already retrying", 2.5),
    ("localBusy", "localBusy", "Local model busy", 4),
    ("inFlight", "inFlight", "Still finishing", 2.5),
)
