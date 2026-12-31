"""Finite orders behind the Mac setup and event-tap replays."""

from itertools import product


def orders(dependencies, prefix=""):
    if len(prefix) == len(dependencies):
        yield prefix
        return
    for event, after in dependencies.items():
        if event not in prefix and all(prerequisite in prefix for prerequisite in after):
            yield from orders(dependencies, prefix + event)


def tap(trace, success, mutation=None):
    """Two workers publish to a single owner. A wait can expire before publication."""
    starting, running, monitor, press = 1, None, None, None
    queued = False
    rejected = set()
    for event in trace:
        if event in "wW":
            worker = 1 if event == "w" else 2
            if starting == worker or mutation == "late worker":
                starting = None
                if success[worker - 1]:
                    running = worker
                    press = worker
                    if worker == 1:
                        queued = True
        elif event in "aA":
            owner = 1 if event == "a" else 2
            if running == owner:
                monitor = owner
            else:
                rejected.add(owner)
                if starting == owner:
                    starting = None
        elif event == "s":
            rejected.add(1)
            starting = running = monitor = press = None
        elif event == "r":
            starting = 2
        elif event == "d" and queued:
            accepted = running is not None and (running == 1 or mutation == "stale input")
            if accepted and running != 1:
                return False
        elif event in "tc" and queued:
            # Timer callback or terminal notice for the first press.
            if running == 1 or mutation == "old completion":
                press = None
        if running in rejected or (monitor is not None and monitor != running):
            return False
        if running == 2 and press != 2:
            return False
    return (running == monitor) and ((running == 2) == (success[1] and trace.index("W") < trace.index("A")))


def meter(trace, heard, mutation=None):
    """Each replacement waits for the previous close. A hold may arrive at any cut."""
    held = True
    capturing = False
    pending = {1}
    generation = 1
    for event in trace:
        if event == "b":
            if not held:
                capturing = True
        elif event == "r" and not capturing:
            generation = 2
            pending.add(2)
            held = True
        elif event in "cC":
            finished = 1 if event == "c" else 2
            pending.discard(finished)
            if generation == finished or mutation == "stale close":
                if not heard[finished - 1] or mutation != "failure only":
                    held = False
        elif event == "u":
            # A device notification after hearing only refreshes the list.
            if heard[0] and generation == 1 and mutation == "reopen":
                held = True
        elif event == "s":
            # Stop retires this operation, but cannot release a draining graph.
            if mutation == "early release":
                held = False
        if held != bool(pending) or (capturing and held):
            return False
    return not held


def practice(trace, mutation=None):
    """The box needs both an eligible start and matching words and receipt."""
    owner, landed, pending, field = None, None, None, None
    saved = set()
    expected = []
    for event in trace:
        if event == "R":
            if mutation != "stale ID":
                owner = None
            landed = pending = field = None
        elif event in "AB" and not landed:
            owner = event.lower()
            pending = None
        elif event == "X" and mutation == "other app":
            owner = "x"
        elif event in "pab12":
            if event in "12":
                field = "a" if event == "1" else "b"
            else:
                saved.add(event)
            if event == "p" and mutation == "pre-entry":
                owner = "p"
            if owner in saved and not landed:
                if mutation == "whole seconds" and owner == "a":
                    # Started at 10.750 after entry at 10.250. The receipt reads 10.000.
                    pass
                elif owner == field:
                    landed, pending = owner, None
                else:
                    pending = owner
        report = event == "H" and (pending == "a" or (mutation == "stale hint" and pending))
        expected.append("!" if report else landed or (pending.upper() if pending else "-"))
    return "".join(expected)


def check(name, cases, predicate, expected, mutants):
    count = 0
    undetected = set(mutants)
    for case in cases:
        count += 1
        if not predicate(*case):
            raise AssertionError((name, case))
        for fault in tuple(undetected):
            if not predicate(*case, mutation=fault):
                undetected.remove(fault)
    if count != expected or undetected:
        raise AssertionError((name, count, undetected))
    print(f"PASS {name}: {count} orders and {len(mutants)} negative controls", flush=True)


def run(directory):
    # w/W worker publication, a/A acknowledgment or timeout, s stop, r restart.
    # d, t and c deliver an old input, timer and session completion.
    tap_orders = orders(dict(w="", a="", s="", r="sa", W="r", A="r", d="w", t="w", c="w"))
    check("tap startup", product(tap_orders, product((False, True), repeat=2)), tap, 12096,
          ["late worker", "stale input", "old completion"])
    # The first result is ready. c/C are graph closes, r is Test Again,
    # s is Stop, u an input change and b a request to dictate.
    meter_orders = orders(dict(c="", r="", C="cr", s="r", u="", b=""))
    check("meter ownership", product(meter_orders, product((False, True), repeat=2)), meter, 600,
          ["stale close", "failure only", "early release", "reopen"])

    # A and B accepted starts, a/b receipts, 1/2 field updates, R reset,
    # X another app, p a delayed pre-entry receipt, H the first hint.
    traces = orders(dict(A="", B="A", a="A", b="B", **{"1": "A", "2": "B"}, R="A", X="", p="", H="a"))
    controls = {"stale ID", "whole seconds", "pre-entry", "other app", "stale hint"}
    cases = directory / "practice.txt"
    count = 0
    with cases.open("w") as stream:
        for trace in traces:
            expected = practice(trace)
            for mutation in tuple(controls):
                if practice(trace, mutation) != expected:
                    controls.remove(mutation)
            stream.write(f"{trace} {expected}\n")
            count += 1
    if count != 75600 or controls:
        raise AssertionError((count, controls))
    print(f"PASS practice model: {count} orders and five negative controls", flush=True)
    return cases
