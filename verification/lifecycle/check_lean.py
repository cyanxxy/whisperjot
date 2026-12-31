"""Check the Mac event histories against Swift fixtures and existing independent oracles."""

from itertools import product
import json
from pathlib import Path
import re
import sys

from verification import clipboard
from verification.continuation.cases import cases as continuation_cases
from verification.hints.cases import cases as hint_cases
from verification.lean_check import ROOT, check, module_theorems
from verification.lifecycle.cases import breaks, flag, refusals, turns

HERE = Path(__file__).resolve().parent
MODULES = ("Continuation", "Gesture", "Interruption", "Clipboard", "Turn", "Hints", "Lifecycle")


def timing(examples):
    for elapsed, wait, late in product((0, 1000, 23999, 24000, 26999, 29000, 29999, 30000, 30001, 31000, 31999),
                                       range(10), (0, 1, 999, 1000, 2000, 60000)):
        available = 32000 - elapsed - 1000 * wait
        admitted = available > 0 and wait <= 8
        expected = f"some {available - late}" if admitted and available > late else "none"
        args = f"32000 {elapsed} {wait * 1000}"
        examples.add(f"example : (Continuation.waitAllowed {args}, Continuation.resend {args} {late} false)"
                     f" = ({flag(admitted)}, {expected}) := rfl")
    for first, second in product((0, 1000, 27000, 28000, 29000, 29999, 30000, 30001, 31999),
                                 (0, 1, 999, 1000, 2000, 3000, 60000)):
        budgets = [32000 - spent for spent in (0, first, first + second) if spent < 30000]
        result = "complete" if len(budgets) == 3 else "kept"
        examples.add("example : let r := Continuation.run 5 32000 none [] "
                     f"[⟨{first}, .more [1] 0⟩, ⟨{second}, .more [1] 0⟩, ⟨0, .done [1] false⟩]; "
                     f"(r.1.map Prod.snd, r.2) = ({budgets}, .{result} {[1] * len(budgets)}) := rfl")


def continuations(examples):
    def tokens(text):
        # The Swift replay separately compares exact spaces and Unicode.
        return [vocab.index(t) for t in re.findall(r"[a-z]+|[.]", text)]

    vocab = ["echo", "last", "next", "."] + ["part" + c for c in "abcde"]
    for row in continuation_cases():
        script, requests, ids = [], [], {}
        for call in row["rounds"]:
            token = call["request"].get("continuation_token")
            request = "none" if token is None else f"some {ids[token]}"
            requests.append(f"({request}, 32000)")
            try:
                body = json.loads(call["body"])
            except json.JSONDecodeError:
                body = {}
            status = body.get("status")
            next_token = body.get("continuation_token")
            output = "".join(c["text"] for step in body.get("steps", []) if step["type"] == "model_output"
                             for c in step["content"] if c["type"] == "text")
            piece = tokens(output)
            if status == "completed" and "steps" in body:
                reply = f".done {piece} false"
            elif status in ("requires_continuation", "incomplete") and next_token:
                reply = f".more {piece} {ids.setdefault(next_token, len(ids))}"
            elif status in ("requires_continuation", "incomplete") and piece:
                reply = f".done {piece} true"
            else:
                reply = ".failed"
            script.append(f"⟨0, {reply}⟩")
        result = {"complete": ".complete", "partial": ".kept", "error": ".error"}[row["verdict"]]
        if result != ".error":
            result += " " + str(tokens(row["text"]))
        examples.add(f"example : Continuation.run 5 32000 none [] [{', '.join(script)}] = "
                     f"([{', '.join(requests)}], {result}) := rfl")


def hints(examples):
    for row in [*hint_cases(), *refusals()]:
        if row["group"] == "bound":
            continue  # nested continuations and transport retries, tested in Swift
        own = row["own"]
        usable = "en" in row["codes"]
        selection = ", ".join(map(flag, [own, row["screen"], row["smart"], usable]))
        replies = [[], []]
        phase, calls = 0, []
        for exchange in row["rounds"]:
            config = exchange["config"]
            terms = config.get("custom_vocabulary", [])
            kind = "bare" if not terms else "dictionary" if terms == own else "combined"
            mode = "smart" if config.get("mode") == "smart" else "hinted" if "language_codes" in config else "plain"
            calls.append(f"(.{kind}, .{mode})")
            if exchange["status"] == 200:
                body = json.loads(exchange["body"])
                text = body["steps"][0]["content"][0]["text"]
                verdict = "incomplete" if body["status"] == "incomplete" else "ok" if text else "empty"
            else:
                verdict = {400: "reject", 401: "auth", 415: "media", 429: "quota"}[exchange["status"]]
            replies[phase].append("." + verdict)
            if verdict == "empty":
                phase = 1
        blocked = "custom_vocabulary" not in row["follow"][0]
        result = {"bad": "reject", "partial": "incomplete"}.get(row["result"], row["result"])
        if verdict == "media":
            result = "media"
        examples.add(f"example : Hints.run ⟨{selection}⟩ [{', '.join(replies[0])}] [{', '.join(replies[1])}]"
                     f" = ⟨[{', '.join(calls)}], .{result}, {flag(blocked)}⟩ := rfl")


def keys(examples):
    data = json.loads((ROOT.parent / "shared/vectors/hotkey-grammar.json").read_text())
    for scenario in data["scenarios"]:
        double = flag(scenario["doubleTapLockEnabled"])
        delay = round(scenario["spaceLockMinimumHold"] * 1000)
        actions, outputs = [], []
        timer = 0
        for row in scenario["steps"]:
            spec = row["expect"]
            label = row.get("event")
            if label == "doubleTapTimeout":
                command = f".timeout {spec['press']} {timer}"
            elif label:
                command = "." + label
            elif "resetPress" in row:
                command = f".refused {row['resetPress']}"
            else:
                command = f".ended {row['sessionEndedPress']}"
            actions.append(f"⟨{double}, {delay}, {round(row.get('at', 0) * 1000)}, {command}⟩")
            intent = "some ." + spec["intent"] if "intent" in spec else "none"
            if "armTimer" in spec:
                if spec["armTimer"] != 0.5:
                    raise ValueError("review double-tap threshold")
                timer += 1
            outputs.append(f"({spec['press']}, {flag(spec['isKeyHeld'])}, {flag(spec['isSessionActive'])}, "
                           f"{intent}, {flag('armTimer' in spec)}, {flag(spec['disarmTimer'])})")
        examples.add(f"example : Gesture.trace {{}} [{', '.join(actions)}] = [{', '.join(outputs)}] := rfl")
    for delay, invalid, lock in product((0, 300), (False, True), (False, True)):
        down = 375 if invalid else 625
        events = [(0, ".hotkeyDown"), (125, ".hotkeyUp")]
        if invalid:
            events.append((250, ".invalidate"))
        events.extend([(down, ".hotkeyDown"), (down + 125, ".hotkeyUp"), (813, ".timeout 1 1"),
                       (813, ".hotkeyDown") if lock else (1250, ".timeout 1 2")])
        script = ", ".join(f"⟨true, {delay}, {ms}, {e}⟩" for ms, e in events)
        last = ".lockIn" if lock else ".shortTapHint"
        examples.add(f"example : let trace := Gesture.trace {{}} [{script}]; "
                     f"((trace.take {len(events)-1}).getLast?.bind (fun o => o.2.2.2.1), "
                     f"trace.getLast?.bind (fun o => o.2.2.2.1)) = (none, some {last}) := rfl")


def boards(examples):
    for own_marker, own_revision in product((False, True), repeat=2):
        revision = 7 if own_revision else 6
        marker = 2 if own_marker else 3
        after = ".user 0" if own_marker and own_revision else ".transcript 2"
        examples.add("example : (Clipboard.refuse ⟨7, .transcript 2, some ⟨7, .user 0⟩⟩ "
                     f"{revision} {marker}).value = {after} := rfl")
    for size in range(4):
        for suffix in product((".sleep", ".wake", ".quit"), repeat=size):
            final = "recovered" if ".sleep" in suffix or ".quit" in suffix else "inserted"
            events = ", ".join([".release", ".closed", *suffix, ".answer"])
            examples.add(f"example : let xs : List Interruption.Action := [{events}]; "
                         f"(xs.foldl Interruption.step {{}}).stage = .{final} := rfl")
    inputs = dict(A=".paste 2", B=".paste 3", X=".user 0", Y=".user 1", a=".user 2", K=".copy 4")
    inputs.update({"-": ".clear", "R": ".restore", "1": ".posted", "2": ".posted"})
    visible = dict(inputs, A=".transcript 2", B=".transcript 3")
    visible["-"] = ".empty"
    for events, expected in [*clipboard.serial(True)[1], *clipboard.posting()]:
        actions = ", ".join(inputs[c] for c in events)
        states = ", ".join(visible[c] for c in expected)
        examples.add(f"example : Clipboard.trace {{}} [{actions}] = [{states}] := rfl")
    for newer_first, success in product((False, True), repeat=2):
        posts = [".failed 1 2", ".posted" if success else ".failed 2 3"]
        if newer_first:
            posts.reverse()
        final = ".user 0" if success else ".copy 3"
        after = ".transcript 3" if success else ".copy 3"
        initial = after if newer_first else ".transcript 3"
        examples.add("example : Clipboard.trace {} [.paste 2, .paste 3, " + ", ".join(posts) +
                     f", .restore] = [.transcript 2, .transcript 3, {initial}, {after}, {final}] := rfl")


def main(directory):
    examples = set()
    for f in (timing, continuations, hints, keys, boards):
        f(examples)
    native = dict(breaks=list(breaks(examples)), turns=list(turns(examples)))
    names = module_theorems(HERE, MODULES)
    imports = [ROOT / "session/Session.lean", ROOT / "dictation/Delivery.lean", ROOT / "reliability/Stream.lean"]
    imports.extend(HERE / f"{module}.lean" for module in MODULES[:-1])
    version = check([HERE / "Lifecycle.lean"], names, sorted(examples), imports=imports)
    directory.mkdir(exist_ok=True)
    (directory / "cases.json").write_text(json.dumps(native))
    (directory / "refusals.jsonl").write_text("".join(json.dumps(case) + "\n" for case in refusals()))
    print(f"PASS Lean {version}: {len(names)} Mac lifecycle theorems, {len(examples)} closed examples",
          {key: len(rows) for key, rows in native.items()})


if __name__ == "__main__":
    main(Path(sys.argv[1]))
