"""Swift replays with the same observations checked by the Lean kernel."""

from itertools import product

from verification.hints.cases import build, configs, stage


def flag(value):
    return "true" if value else "false"


def breaks(examples):
    # No suspension until the stop callback. In particular wake may
    # precede that callback, and quit may supersede the sleep queue.
    actions = dict(S=".sleep", W=".wake", F=".release", Q=".quit")
    for start, size, quit_now in product(("S", "FS"), range(4), (False, True)):
        for more in product("SWF", repeat=size):
            order = start + "".join(more) + ("Q" if quit_now else "")
            awake = order.rfind("W") > order.rfind("S")
            status = "saved" if quit_now else "queued" if awake else "held"
            trace = [actions[c] for c in order] + [".closed"]
            edges = "[" + ", ".join(trace) + "]"
            final = "saved" if quit_now else "recovered"
            examples.add(f"example : let xs : List Interruption.Action := {edges}; "
                         "let s := xs.foldl Interruption.step {}; "
                         "(s.stage, ([Interruption.Action.drain true, .wake, .wake, .drain true, .answer]"
                         f".foldl Interruption.step s).stage) = (.{status}, .{final}) := rfl")
            yield dict(order=order, stage=status)


def turns(examples):
    # P = preview, A/B = finalized words, X = unset input text. Only
    # SMART interprets an unset field as an explicit empty replacement.
    for smart, size in product((False, True), range(4)):
        for updates in product("PABX", repeat=size):
            events = [".beginEnd"]
            finals = []
            for item in updates:
                if item == "P":
                    events.append(".preview [9]")
                elif item != "X" or smart:
                    words = {"A": [1], "B": [2], "X": []}[item]
                    events.append(f".final {words}")
                    finals.append(words)
            events += [".complete", ".flushed"]
            words = (finals[-1] if smart else sum(finals, [])) if finals else None
            expected = "none" if words is None else f"some {words}"
            examples.add(f"example : let xs : List Turn.Event := [{', '.join(events)}]; "
                         f"Turn.finish {flag(smart)} (xs.foldl Turn.step {{}}) true false 4 8 = {expected} := rfl")
            text = None if words is None else " ".join("AB"[n-1] for n in words)
            yield dict(smart=smart, updates="".join(updates), text=text)


def refusals():
    # 415 and daily quota may arrive at any depth of the language and
    # vocabulary fallbacks. Each case must stop at that exact position.
    for end, position in product(("media", "quota"), range(6)):
        own, screen = [f"Term{end}{position}"], ["Window"]
        codes, locales = ["en", "fa"], ["en-US", "fa-IR"]
        choices = configs(False, locales, own, screen)
        rounds = stage(choices, position, end)
        yield build("stop", False, codes, own, screen, locales, rounds, "bad" if end == "media" else end, False)
