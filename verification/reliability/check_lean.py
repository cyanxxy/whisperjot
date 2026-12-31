"""Audit Mac reliability proofs and reduce the native replay expectations in Lean."""

from itertools import product
import json
from pathlib import Path
import re
import sys

from verification import learning
from verification.deletion.cases import schedules
from verification.lean_check import ROOT, check, module_theorems
from verification.reconciliation.cases import cases as reindex_cases
from verification.reliability import cases
from verification.reliability.cases import flag

HERE = Path(__file__).resolve().parent
MODULES = ("Recovery", "Retention", "Drain", "Revision", "Stream", "Insertion", "Learning", "Notices", "Correction", "RetryUI")


def vector(name):
    return json.loads((ROOT.parent / f"shared/vectors/{name}.json").read_text())


def symbols(names):
    if any(not re.fullmatch(r"[a-zA-Z_]+", name) for name in names):
        raise ValueError(f"invalid Lean constructors {names}")
    return "[" + ", ".join("." + name for name in names) + "]"


def history(examples):
    recovery = vector("recovery")
    if (recovery["maxAttempts"], recovery["retryWindowSeconds"]) != (5, 86400):
        raise ValueError("review retry bounds")
    for row in recovery["triage"]:
        args = " ".join(flag(row[k]) for k in ("hasTranscript", "hasAudio", "isMostRecent"))
        examples.add(f"example : Recovery.triage {args} = .{row['disposition']} := rfl")
    triggers = vector("drain-triggers")
    examples.add(f"example : Drain.order = {symbols(triggers['order'])} := rfl")
    for row in triggers["drains"]:
        examples.add(f"example : Drain.plan {symbols(row['pending'])} = {symbols(row['expect'])} := rfl")
    codes = ["auth", "local_model", "model", "network", "quota", "rate_limit", "timeout"]
    for row in triggers["triggers"]:
        t = row["name"]
        examples.add(f"example : Drain.liftQuota .{t} = {flag(row['mayLiftQuota'])} := rfl")
        examples.add(f"example : {symbols(codes)}.filter (Drain.failedCode .{t}) = "
                     f"{symbols(row['failedCodes'])} := rfl")
    for row in vector("retry-disposition")["cases"]:
        examples.add(f"example : Drain.classify {flag(row['online'])} .{row['error']['kind']} = "
                     f".{row['expect']['disposition']} := rfl")
    for row in vector("retention")["cases"]:
        days = row["audioRetentionDays"]
        raw = "some 1" if row["hasTranscript"] else "none"
        meta = f"⟨0, {raw}, none, {flag(row['isPartial'])}, {flag(row['status'] == 'silent')}⟩"
        examples.add(f"example : Retention.due ({days}) ({row['ageSeconds']}) {meta} = "
                     f"{flag(row['sweepPurges'])} := rfl")
        examples.add(f"example : Retention.immediate ({days}) {meta} (some {meta}) = "
                     f"{flag(row['finishPurges'])} := rfl")


def revisions(examples):
    # Numeric IDs preserve equality. Different lengths exercise the partial guard.
    ids = {s: f"some {i}" for i, s in enumerate(("old", "fix", "decoded", "replacement", "part", "new", "longer"))}
    ids["none"] = "none"
    events = dict(S=".beginRetry", R=".answer", W=".sweep", I=".reindex", A=".correct 1", B=".correct 0")
    replies = dict(full="(some ⟨2, 3, false, 7⟩)", partial="(some ⟨2, 3, true, 7⟩)", offline="none",
                   new="(some ⟨5, 5, false, 3⟩)", longer="(some ⟨6, 6, true, 6⟩)", timeout="none")

    def start(prior, order, days, reply):
        trace = "[" + ", ".join(events[x] for x in order) + "]"
        old = f"⟨{ids[prior]}, {ids[prior]}, {flag(prior == 'part')}, {len(prior)}, 0⟩"
        return (f"example : let xs : List Revision.Event := {trace}; "
                f"let s := xs.foldl (Revision.step ({days}) {replies[reply]}) {{ words := {old} }}; ")

    for prior, reply, days, order, called, audio, raw, short, kind in reindex_cases():
        kind = "partialText" if kind == "partial" else kind
        examples.add(start(prior, order, days, reply) +
                     "(s.called, s.audio, s.words.raw, s.words.incomplete, s.receipt) = "
                     f"({flag(called)}, {flag(audio)}, {ids[raw]}, {flag(short)}, .{kind}) := rfl")
    for order, reply, days, raw, clean, audio, _ in schedules():
        examples.add(start("old", order, days, reply) + "(s.words.raw, s.words.clean, s.audio) = "
                     f"({ids[raw]}, {ids[clean]}, {flag(audio)}) := rfl")


def evidence(examples):
    events = dict(X=".spelling false", x=".spelling false", Y=".spelling true", C=".casing",
                  D=".decline", E=".explicit", A=".allow", R=".reset", N=".wait 2592000", O=".wait 2678400")
    for trace, observed in learning.evidence()[1]:
        inputs = "[" + ", ".join(events[c] for c in trace) + "]"
        masks = [int(c, 16) for c in observed]
        examples.add(f"example : Learning.trace {{}} {inputs} = {masks} := rfl")
    # The second batch carries a newer payload even if the operation is
    # identical. Compare the whole ordered result, including that payload.
    ops = ("create", "casing", "spelling", "both")

    def items(batch, newer):
        return "[" + ", ".join(f"⟨{i // 4}, {int(i // 4 in newer)}, .{ops[i % 4]}⟩" for i in batch) + "]"

    for left, right in product(learning.notices(), repeat=2):
        changed = {i // 4 for i in right}
        expected = items(learning.merge(left, right), changed)
        examples.add(f"example : List.foldl Notices.add {items(left, set())} {items(right, changed)}"
                     f" = {expected} := rfl")
    for change, later in product(("casing", "spelling", "both"), (False, True)):
        casing = change != "spelling"
        spelling = change != "casing"

        def entry(has_case, chosen, alias):
            value = "none" if not alias else f"some {alias}"
            return f"⟨0, 1, true, false, {flag(has_case)}, {flag(chosen)}, {value}, {flag(alias == 1)}⟩"

        old = entry(casing, False, int(spelling))
        current = entry(casing, later and casing, 2 if later and spelling else int(spelling))
        expected = current if later else entry(False, False, 0)
        examples.add(f"example : Learning.undo {old} .{change} (some {current}) = some {expected} := rfl")


def corrections(examples):
    # The Swift action also checks whitespace trimming before this decision.
    for ok, refreshed, draft in product((False, True), (False, True), (None, 0, 1, 2)):
        current = int(refreshed)
        write = draft not in (None, current)
        fixed = draft if write and ok else current
        value = "none" if draft is None else f"some {draft}"
        examples.add(f"example : let result := Correction.save ⟨{current}, none, 0, {value}, true⟩ {flag(ok)}; "
                     f"(Correction.shown result.view, result.view.editing, result.write, result.learn) = "
                     f"({fixed}, {flag(write and not ok)}, {flag(write)}, {flag(write and ok and draft != 0)}) := rfl")
    # One row in the same folder. A raw-only change or an intervening
    # revision can invalidate an edit even after the visible spelling returns.
    versions = ["⟨1, 1, some 0, 0, 0⟩", "⟨1, 1, some 0, 1, 0⟩", "⟨1, 1, some 1, 1, 0⟩",
                "⟨1, 1, some 0, 0, 2⟩"]
    for shown, live, confirmed, writable in product(range(2), range(4), (False, True), (False, True)):
        confirm = f"some {versions[shown]}" if confirmed else "none"
        editor = f"⟨{versions[0]}, {versions[shown]}, 2, {confirm}⟩"
        store = f"⟨{versions[live]}, true, {flag(writable)}⟩"
        saved = shown == live and bool(shown) == confirmed and writable
        credit = "some (0, 2)" if saved else "none"
        examples.add(f"example : Correction.learning {store} {editor} = {credit} := rfl")


def files(examples):
    for kind in ("master", "legacy", "orphan", "active", "unrelated"):
        for mask in range(32):
            bits = [(mask & (1 << i)) != 0 for i in range(5)]
            regular, due, startup, backup, success = bits
            owned = kind == "master" and due or kind in ("legacy", "orphan") and (due or startup and backup)
            args = " ".join(map(flag, bits))
            examples.add(f"example : Retention.cleanup .{kind} {args} = {flag(regular and success and owned)} := rfl")


def insertion(examples):
    for ax, mask in product(("landed", "secureField", "focusElsewhere", "focusUnknown", "notPossible"), range(32)):
        secure, later, post, allow, same = (bool(mask & (1 << i)) for i in range(5))
        attempt = f"⟨{flag(secure)}, .{ax}, {flag(later)}, {flag(post)}, .read, true⟩"
        pid = 1 if same else 2
        focus = f"⟨some 1, some {pid}, some {pid}, false, {flag(later)}, true⟩"
        blocked = secure or ax == "secureField" or (later and ax != "landed")
        board = not blocked and ax != "landed"
        route = "blocked" if blocked else "direct" if not board else "confirmedPaste" if post else "copied"
        submit = not blocked and not later and same and allow and ax != "focusElsewhere" and (ax == "landed" or post)
        examples.add(f"example : let a : Insertion.Attempt := {attempt}; "
                     f"(Insertion.route a, Insertion.useBoard a, Insertion.sendReturn a {focus} {flag(allow)})"
                     f" = (.{route}, {flag(board)}, {flag(submit)}) := rfl")
    for outcome, message, _, _ in cases.NOTICES:
        expected = f"some .{message}" if message else "none"
        examples.add(f"example : RetryUI.notice (.{outcome}) = ({expected}, {flag(message == 'saved')}) := rfl")


def main(path):
    examples = set()
    for generate in (history, revisions, evidence, corrections, files, insertion):
        generate(examples)
    native = {f.__name__: list(f(examples)) for f in (cases.recovery, cases.drain, cases.retention, cases.streams)}
    imports = [ROOT / "session/Session.lean", ROOT / "dictation/Delivery.lean", ROOT / "dictation/Batch.lean"]
    imports.extend(HERE / f"{module}.lean" for module in MODULES[:-1])
    names = module_theorems(HERE, MODULES)
    version = check([HERE / "RetryUI.lean"], names, sorted(examples), imports=imports)
    path.write_text(json.dumps(native))
    print(f"PASS Lean {version}: {len(names)} Mac reliability theorems, {len(examples)} closed examples",
          {key: len(rows) for key, rows in native.items()})


if __name__ == "__main__":
    main(Path(sys.argv[1]))
