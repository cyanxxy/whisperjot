"""Check the selection proofs and write the cases that the Swift suites replay.

    python3 -m verification.selection.check_lean /tmp/selection.json
    JOT_SELECTION_CASES=/tmp/selection.json ./macos/scripts/test.sh \\
        --filter 'ServiceMonitorTests|CredentialSaveTests'
"""

import json
from pathlib import Path
import sys

from verification.lean_check import check, module_theorems
from verification.selection import cases, wiring

HERE = Path(__file__).resolve().parent
MODULES = ("Selection", "Corrections", "Saves")


def chunks(rows, size=40):
    for i in range(0, len(rows), size):
        yield rows[i:i + size]


def trace(event):
    name, i = event.split(":")
    if name in ("cancel", "edit"):
        return f".unwant {i}"
    if name in ("accept", "reject", "offline", "refuse"):
        return f".answer {i} .{name}"
    return f".start {i}" if name == "start" else f".{name}"


def saves(rows):
    for part in chunks(rows):
        runs = ", ".join("run {} {} [{}]".format(*r["shapes"], ", ".join(map(trace, r["events"]))) for r in part)
        ends = ", ".join("({}, {}, {})".format(
            r["pair"][0], "none" if r["pair"][1] == 4 else f"some {r['pair'][1]}", r["commits"]) for r in part)
        yield f"open Saves in example : [{runs}] = [{ends}] := by decide"


def corrections(rows):
    for part in chunks(rows):
        runs = ", ".join("replay (begin {} {} {} {}) [{}]".format(
            *r["start"], r["problem"], ", ".join(f"({a}, {b}, {c}, {d})" for a, b, c, d in r["steps"])) for r in part)
        ends = ", ".join(f"({r['drains']}, {r['held']})" for r in part)
        yield f"open Corrections in example : [{runs}] = [{ends}] := by decide"


def replies(rows):
    for part in chunks(rows):
        runs = ", ".join("replayReply " + " ".join(map(str, row[:6])) for row in part)
        ends = ", ".join(f"({row[6]}, {row[7]})" for row in part)
        yield f"open Corrections in example : [{runs}] = [{ends}] := by decide"


def main(path):
    native = dict(saves=list(cases.saves()), corrections=list(cases.corrections()), replies=list(cases.replies()))
    # The struct replays every case. Lean reduces an even sample of the longest.
    single = [r for r in native["corrections"] if len(r["steps"]) == 1]
    longer = [r for r in native["corrections"] if len(r["steps"]) > 1]
    sample = single[::3] + longer[::4]
    examples = [*saves(native["saves"]), *corrections(sample), *replies(native["replies"])]
    names = module_theorems(HERE, MODULES)
    version = check([HERE / f"{name}.lean" for name in MODULES], names,
                    ["set_option maxRecDepth 100000", *examples])
    path.write_text(json.dumps(native))
    print(f"PASS Lean {version}: {len(names)} selection theorems, {len(native['saves'])} overlapping saves, "
          f"{len(sample)} of {len(native['corrections'])} corrections, {len(native['replies'])} service replies reduced")
    wiring.main()


if __name__ == "__main__":
    main(Path(sys.argv[1]))
