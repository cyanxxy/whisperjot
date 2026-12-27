"""Compare the Lean reducer with the entire Swift/C# transition vector."""

import json
from pathlib import Path
import re

from verification.lean_check import ROOT, check

HERE = Path(__file__).resolve().parent
THEOREMS = ("terminalStep", "terminalStable", "cancelBoundary", "cancelStaysCancelled",
            "recordingFailure", "transcriptionGate", "insertionGate", "advances", "sessionBound",
            "insertionStep", "insertionBound", "oneInsertionPerStart",
            "matchingStep", "matchingHistory", "stopFinalizesRecording")


def constructor(name):
    if name == "recording":
        return "(.recording false)"
    if name == "recording:locked":
        return "(.recording true)"
    if not re.fullmatch(r"[a-zA-Z]+(:[a-zA-Z]+)?", name):
        raise ValueError(f"review session label {name!r}")
    tag, _, payload = name.partition(":")
    return f"(.{tag} .{payload})" if payload else f".{tag}"


def correspondence(vector):
    states, events = vector["states"], vector["events"]
    if len(set(states)) != 28 or len(set(events)) != 43:
        raise ValueError("review session state and event coverage")
    table = {}
    for edge in vector["transitions"]:
        key = edge["from"], edge["on"]
        if key in table or key[0] not in states or key[1] not in events or edge["to"] not in states:
            raise ValueError(f"invalid session transition {edge}")
        table[key] = edge["to"]

    yield "namespace Session"
    # Exhaustive matches also catch missing constructors or duplicate labels.
    for domain, names in (("State", states), ("Event", events)):
        yield f"def encode{domain} : {domain} → Nat"
        for index, name in enumerate(names):
            yield f"  | {constructor(name)} => {index}"
    for state in states:
        for event in events:
            target = table.get((state, event))
            expected = "none" if target is None else "some " + constructor(target)
            yield f"example : step {constructor(state)} {constructor(event)} = {expected} := rfl"
    yield "end Session"


def main():
    vector = json.loads((ROOT.parent / "shared/vectors/state-machine.json").read_text())
    version = check([HERE / "PillSession.lean"], [f"Session.{name}" for name in THEOREMS],
                    correspondence(vector), imports=[HERE / "Session.lean", ROOT / "hud/lean/Pill.lean"])
    moves = len(vector["transitions"])
    total = len(vector["states"]) * len(vector["events"])
    print(f"PASS Lean {version}: {len(THEOREMS)} session theorems, "
          f"{moves} accepted and {total - moves} ignored transitions")


if __name__ == "__main__":
    main()
