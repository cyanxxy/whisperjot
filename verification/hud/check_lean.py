"""Check the Lean theorems and compare every control decision with the replay graph."""

from itertools import chain
from pathlib import Path

from verification.lean_check import check
from verification.hud.controls import PROCESSING, enumerate_edges
from verification.hud.notices import checked_graph

HERE = Path(__file__).resolve().parent / "lean"
EVENTS = {
    "A": "start", "B": "headset", "R": "ready", "H": "audio", "L": "lock",
    "N": "coach", "D": "dismiss", "F": "release", "X": "stop", "C": "cancel",
    "S": "timeout", "V": "live", "K": "correct", "E": "clear", "Z": "fail",
    "T": "transcribe", "I": "insert", "U": "finish",
}
REASONS = {"M": "partialTranscript", "G": "microphoneGap"}
THEOREMS = ("controlsFollowHistory", "stopAction", "handsFreeStop", "slowFeedback",
            "distinctWarnings", "warningOrder", "warningProgress", "atMostTwo", "warningWithinTwo")


def state(frame):
    if frame.session == "warming":
        return f"(.warming {str(frame.waiting).lower()})"
    if frame.session in ("held", "locked"):
        overlay = "headset" if frame.waiting else "coaching" if frame.notice else "clear"
        return f"(.recording {str(frame.session == 'locked').lower()} .{overlay})"
    if frame.session in PROCESSING:
        return f"(.processing .{frame.session} {str(frame.slow).lower()} .{frame.preview})"
    return "." + frame.session


def correspondence(paths, edges):
    # Check closed equalities by kernel reduction. A missing edge is a
    # decision too: Lean must reject that event at this source state.
    table = {(before, trace[-1]): after for before, trace, after in edges}
    if len(table) != len(edges) or {code for _, code in table} != EVENTS.keys():
        raise ValueError("review duplicate or changed HUD events")
    if len(set(map(state, paths))) != len(paths):
        raise ValueError("distinct replay states map to the same Lean state")
    yield "namespace Pill"
    # Missing constructors and duplicate mappings fail elaboration.
    yield "def eventCode : Event → String"
    for code, event in EVENTS.items():
        yield f'  | .{event} => "{code}"'
    for before in paths:
        source = state(before)
        yield f"example : display {source} = .{before.display()} := rfl"
        for code, event in EVENTS.items():
            target = table.get((before, code))
            expected = "none" if target is None else "some " + state(target)
            yield f"example : step {source} .{event} = {expected} := rfl"
    yield "end Pill"


def warning_checks(edges):
    def queue(reasons):
        return "[" + ", ".join("." + REASONS[w] for w in reasons) + "]"

    yield "namespace Pill"
    for before, trace, after in edges:
        code = trace[-1].upper()
        if code in REASONS:
            signal = f"(.offer .{REASONS[code]})"
        elif code in ("C", "D"):
            signal = ".opportunity"
        else:
            signal = ".other"
        visible = after.visible
        selected = visible if visible in REASONS and visible != before.visible else ""
        yield (f"example : warningStep (α := Reason) {queue(before.warnings)} {signal} = "
               f"({queue(after.warnings)}, {queue(selected)}) := rfl")
    yield "end Pill"


def main():
    paths, edges, _ = enumerate_edges()
    warnings = checked_graph()
    version = check([HERE / "Pill.lean", HERE / "Warnings.lean"],
                    [f"Pill.{name}" for name in THEOREMS],
                    chain(correspondence(paths, edges), warning_checks(warnings)))
    print(f"PASS Lean {version}: {len(THEOREMS)} pill theorems, {len(paths)} displays, "
          f"{len(edges)} accepted and {len(paths) * len(EVENTS) - len(edges)} excluded transitions, "
          f"{len(warnings)} warning edges")


if __name__ == "__main__":
    main()
