"""When a restarted microphone means that words were lost.

One recording, from key-down to its result. The user is told to speak at
once, or only when the first sound arrives, and that decision is taken from
the transport at key-down. Until the first frame is saved the graph may
change route up to five times and the first-buffer watchdog may restart it
twice. After that the same causes leave a gap in the middle. The transport
can change at any point.

`lost` is an independent observer: a watchdog restart happened with nothing
saved, after the user had already been told to speak.
"""

from dataclasses import dataclass, replace


@dataclass(frozen=True)
class State:
    cue_waits: bool          # What the user was told. Fixed at key-down.
    bluetooth: bool          # What the transport says now.
    phase: str = "opening"   # opening, saved, done
    changes: int = 0
    first: int = 0
    # What the engine reports.
    restarted: bool = False
    zero_gap: bool = False
    positive_gap: bool = False
    # What the rule would see if it asked for the transport at the restart.
    immediate_at_restart: bool = False
    # Observers.
    lost: bool = False
    middle: bool = False


def steps(s):
    if s.phase == "done":
        return
    yield "transport", replace(s, bluetooth=not s.bluetooth)
    saved = s.phase == "saved"
    if s.changes < 5:
        yield "route", replace(s, changes=s.changes + 1, zero_gap=s.zero_gap or not saved,
                               positive_gap=s.positive_gap or saved, middle=s.middle or saved)
    if s.first < 2:
        yield "watchdog", replace(
            s, first=s.first + 1, restarted=s.restarted or not saved,
            positive_gap=s.positive_gap or saved, middle=s.middle or saved,
            immediate_at_restart=s.immediate_at_restart or (not saved and not s.bluetooth),
            lost=s.lost or (not saved and not s.cue_waits))
    if not saved:
        yield "sound", replace(s, phase="saved", first=0)
    yield "key-up", replace(s, phase="done")


def shipped(s):
    return s.restarted and not s.cue_waits


RULES = {
    "a positive gap only": lambda s: False,
    "every zero marker": lambda s: s.zero_gap,
    "transport at the restart": lambda s: s.immediate_at_restart,
}


def explore():
    traces = {State(waits, waits): () for waits in (False, True)}
    queue = list(traces)
    for s in queue:
        for name, after in steps(s):
            if after not in traces:
                traces[after] = traces[s] + (name,)
                queue.append(after)
    return traces


def mistakes(rule, traces):
    """Finished recordings whose warning for this cause is missing or false."""
    return [(trace, s) for s, trace in traces.items() if s.phase == "done" and rule(s) != s.lost]


def main():
    traces = explore()
    finished = sum(s.phase == "done" for s in traces)
    wrong = mistakes(shipped, traces)
    if wrong:
        raise AssertionError(wrong[0])
    # A hole in the middle is still reported by the marker it always had.
    if any(s.middle and not s.positive_gap for s in traces):
        raise AssertionError("a later gap lost its marker")
    print(f"PASS lost opening: {len(traces)} states, {finished} finished recordings")
    for name, rule in RULES.items():
        wrong = mistakes(rule, traces)
        if not wrong:
            raise AssertionError(f"control was not caught: {name}")
        trace, s = min(wrong, key=lambda pair: len(pair[0]))
        kind = "missed" if s.lost else "false"
        print(f"PASS opening control, {name}: {kind} warning after {'/'.join(trace)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
