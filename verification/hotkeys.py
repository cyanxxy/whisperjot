"""Finite hotkey reference and shortest transition-cover traces.

The capture key is already classified. F means timing-free Space, M a
modifier with a hold delay. The press counter is history, not state: only
equality to the current press can affect routing. See README for the alphabet.
"""

import sys
from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Router:
    phase: str = "I"  # idle, Short, Hold, Long, Pending second tap, locKed
    down: bool = False
    double: bool = False
    external: bool = False
    invalidated: bool = False
    # 0 = up, 1 = down and passed, 2 = down and consumed
    space: int = 0
    escape: int = 0
    letter: int = 0


def events(s):
    yield from "duseacSEAtxzrZRf"
    if s.phase == "S":
        yield "h"
    if s.phase in "SH":
        yield "l"
    if s.phase == "P":
        yield "w"
    if not (s.space or s.escape or s.letter):
        yield "g"


def route(s, event, mode, *, mac=False, swallow_repeat=True, stale_end=False, immediate_lock=False):
    """Return next state, intent, consume policy, timer command."""
    phase = s.phase
    intent, consume, timer = "-", "-", "-"
    if event == "d" and not s.down:
        consume = "m"  # the binding itself is consumed only on Mac
        s = replace(s, down=True)
        if phase == "I":
            phase, intent = "S", "B"
        elif phase == "P":
            if s.invalidated:
                phase, timer = "S", "D"
            else:
                phase, intent, timer = "K", "L", "D"
        elif phase == "K":
            phase, intent = "I", "F"
    elif event in "ug" and s.down:
        consume = "m" if event == "u" else "-"
        s = replace(s, down=False)
        if phase == "S" and s.double:
            phase, timer = "P", "+"
        elif phase in "SHL":
            intent = "T" if phase == "S" else "F"
            phase = "I"
    elif event in "seacSEA":
        field = {"s": "space", "c": "space", "e": "escape", "a": "letter"}[event.lower()]
        previous = getattr(s, field)
        if event.isupper() or previous:
            if previous == 2 and (event.isupper() or swallow_repeat):
                consume = "+"
            if event.isupper():
                s = replace(s, **{field: 0})
        else:
            if event == "e":
                if phase != "I":
                    intent, consume, phase = "C", "+", "I"
                elif s.external:
                    intent, consume = "X", "+"
            elif event == "s" and (phase in "HL" or (phase == "S" and (mode == "F" or immediate_lock))):
                phase, intent, consume = "K", "L", "+"
            elif phase in "SHP":
                phase, intent = "I", "A"
            s = replace(s, **{field: 2 if consume == "+" else 1})
    elif event == "t":
        s = replace(s, double=not s.double)
    elif event == "x":
        s = replace(s, external=not s.external)
    elif event == "w":
        phase, intent = "I", "T"
    elif event == "h":
        phase = "H"
    elif event == "l":
        phase = "L"
    elif event in "zr" or (event == "Z" and stale_end):
        phase = "I"
    # Reset is a void operation. A timer left over after refusal is harmless
    # in idle, and the platform invalidates it when a later press takes over.
    if s.phase == "P" and phase != "P" and event not in "wr":
        timer = "D"
    invalidated = phase == "P" and (s.invalidated or not s.double)
    return replace(s, phase=phase, invalidated=invalidated), intent, consume, timer


def transitions(mode, **mutations):
    paths = {Router(): ("", "", 0)}
    queue = deque(paths)
    while queue:
        s = queue.popleft()
        prefix, previous, count = paths[s]
        for event in events(s):
            target, intent, consume, timer = route(s, event, mode, **mutations)
            trace = prefix + event
            # One observation per input. The output also pins which press
            # owns each intent. X denotes an external (negative) cancel ID.
            serial = count + int(intent == "B")
            phase = "P" if target.phase == "P" else "D" if target.phase in "SHL" else target.phase
            output = previous + intent + consume + timer + phase + str(int(target.down)) + str(serial)
            yield s, event, target, intent, consume, timer, trace, output
            if target not in paths:
                paths[target] = trace, output, serial
                queue.append(target)


def check(require, **mutations):
    states = set()
    edges = 0
    for mode in "FM":
        for s, event, target, intent, consume, timer, trace, _ in transitions(mode, **mutations):
            states.add((mode, s))
            edges += 1
            where = f"{mode} {trace}"
            require(target.phase not in "SHL" or target.down, f"orphaned hold at {where}")
            require(target.phase != "P" or not target.down, f"held pending tap at {where}")
            if event in "ZRf":
                require(s == target and intent == timer == consume == "-", f"stale effect at {where}")
            if intent == "B":
                require(event == "d" and not s.down and s.phase == "I", f"phantom start at {where}")
            if event in "seacSEA":
                key = {"s": s.space, "c": s.space, "a": s.letter, "e": s.escape}[event.lower()]
                if key or event.isupper():
                    require(intent == "-" and (consume == "+") == (key == 2), f"echo changed ownership at {where}")
            if event in "ac" and not (s.letter if event == "a" else s.space):
                require(consume == "-" and intent != "L", f"chord swallowed at {where}")
            if event == "s" and not s.space and mode == "M" and s.phase == "S":
                require(intent == "A" and consume == "-", f"early modifier chord locked at {where}")
            if timer == "+":
                require(s.double and target.phase == "P", f"unexpected timer at {where}")
            if s.phase == "P" and target.phase != "P" and event not in "rw":
                require(timer == "D", f"live timer after leaving pending at {where}")
            if s.phase != "I":
                # A release for an existing Esc precedes a fresh press.
                before = route(s, "E", mode)[0]
                after, cancel, eaten, _ = route(before, "e", mode)
                require(after.phase == "I" and cancel == "C" and eaten == "+", f"Esc cannot stop {where}")
    return f"{len(states)} router states, {edges} edges"


@dataclass(frozen=True)
class Tap:
    router: Router = Router(double=True)
    step: int = 0
    elapsed: bool = False
    due: bool = False


def timer(explore, require, *, check_expiry=True):
    """Split expiry from callback delivery. After a second down edge, hold
    for 750 ms, then release. A valid double tap is allowed to stay locked.
    """
    def successors(t):
        if t.step == 4:
            require(not t.elapsed or t.router.phase == "I", "expired tap left hands-free active")
            return
        if t.step == 2:
            if not t.elapsed:
                yield "500 ms elapse", replace(t, elapsed=True, due=True, router=replace(t.router, invalidated=check_expiry))
            elif t.due:
                router = route(t.router, "w", "M")[0]
                yield "deliver timeout", replace(t, router=router, due=False)
        event = "dudu"[t.step]
        before = t.router
        if t.step == 3 and before.phase == "S":
            before = route(before, "h", "M")[0]
        target, _, _, timer_effect = route(before, event, "M")
        label = ("first down", "tap release", "second down", "release after hold")[t.step]
        yield label, replace(t, router=target, step=t.step + 1, due=t.due and timer_effect != "D")

    states, edges = explore(Tap(), successors)
    return f"{len(states)} states, {edges} edges"


@dataclass(frozen=True)
class Combo:
    modifier: bool = False
    space: bool = False
    extra: bool = False


def combo(explore, require, *, check_repeat=True):
    """Windows Space bindings up to their first Begin. The hook passes
    ordinary Space to the router, which tracks it in _down. The combo
    trigger check runs before that router gets to classify a repeat.
    """
    def successors(c):
        yield "modifier up" if c.modifier else "modifier down", replace(c, modifier=not c.modifier)
        yield "extra up" if c.extra else "extra down", replace(c, extra=not c.extra)
        if c.space:
            yield "Space up", replace(c, space=False)
        if c.modifier and not c.extra and not (check_repeat and c.space):
            require(not c.space, "Space repeat started capture")
        else:
            yield "Space down", replace(c, space=True)

    states, edges = explore(Combo(), successors)
    return f"{len(states)} states, {edges} edges"


def resync(require, *, preserve=True):
    """Reinstall while a gesture is still held but the modifier was released.
    A swallowed key must retain its down edge until physical release.
    """
    inspected = set()
    for source, _, _, _, _, _, trace, _ in transitions("M"):
        if source in inspected or not source.down:
            continue
        inspected.add(source)
        released = route(source, "g", "M")[0]
        for field, event in (("space", "s"), ("escape", "e")):
            if getattr(source, field) != 2:
                continue
            fresh = released if preserve else replace(released, **{field: 0})
            _, intent, consume, _ = route(fresh, event, "M")
            require(intent == "-" and consume == "+",
                    f"{trace[:-1]} → lost modifier release → resync → {field} repeat escaped")
    return f"{len(inspected)} held states"


if __name__ == "__main__":
    for kind in "FM":
        for *_, events_seen, observations in transitions(kind, mac="--mac" in sys.argv):
            print(kind, events_seen, observations)
