"""Owner delivery orders after the microphone opens, before stop completes.

CaptureLoop resolves opened before pumping. Resolution enables the async
start continuation. It doesn't put it in the owner's FIFO synchronously.
Both the writer and the device can publish a fault before that continuation.
"""

from collections import Counter
from itertools import permutations, product


def run(order, *, remember=False, revive=False, double_stop=False):
    state = "warming"
    pending_lock = False
    deferred_fault = False
    stops = 0
    for event in order:
        recording = state in ("recording", "locked")
        owns_capture = state == "warming" or recording
        if event == "start" and (state == "warming" or revive):
            state = "locked" if pending_lock else "recording"
            if deferred_fault:
                state = "finalizing"
                stops += 1
        elif event == "lock":
            if state == "warming":
                pending_lock = True
            elif recording:
                state = "locked"
        elif event in ("engine died", "write failed"):
            if recording:
                state = "finalizing"
                stops += 1
            elif remember and state == "warming":
                deferred_fault = True
        elif event == "release" and owns_capture:
            stops += 1
            state = "finalizing"
        elif event == "cancel":
            if owns_capture or double_stop and state == "finalizing":
                stops += 1
            state = "cancelled"
    return state, stops


def orders():
    for faults, lock, user in product(
            ((), ("engine died",), ("write failed",), ("engine died", "write failed")),
            ((), ("lock",)), ((), ("release",), ("cancel",), ("release", "cancel"))):
        # Observe owner operations at callback boundaries. Only the relative
        # order of the two commands from the same user is constrained here.
        for order in permutations(("start",) + faults + lock + user):
            if len(user) == 2 and order.index("release") > order.index("cancel"):
                continue
            yield order


def check(**options):
    violations = Counter()
    shortest = {}
    totals = Counter()
    for order in orders():
        state, stops = run(order, **options)
        totals[state] += 1
        command = "release" in order or "cancel" in order
        failed = "engine died" in order or "write failed" in order
        reason = None
        if stops > 1:
            reason = "duplicate stop"
        elif "cancel" in order and state != "cancelled":
            reason = "cancel revived"
        elif command and stops != 1:
            reason = "user stop lost"
        elif command and state not in ("finalizing", "cancelled"):
            reason = "release revived"
        elif failed and stops == 0:
            reason = "terminal notice lost"
        elif not command and not failed and state != ("locked" if "lock" in order else "recording"):
            reason = "healthy session changed"
        if reason:
            violations[reason] += 1
            if reason not in shortest or len(order) < len(shortest[reason]):
                shortest[reason] = order
    return totals, violations, shortest


def main():
    totals, failures, traces = check()
    print(f"Windows opening: {sum(totals.values())} owner orders, {dict(totals)}")
    if check(remember=True)[1]:
        raise AssertionError("deferred-fault reference failed")
    for option, expected in (("revive", "cancel revived"), ("double_stop", "duplicate stop")):
        if expected not in check(**{option: True})[1]:
            raise AssertionError(f"missed control: {option}")
        print(f"PASS opening control: {expected}")
    for reason, count in failures.items():
        print(f"FAIL Windows opening {reason}: {count} orders, " + " -> ".join(traces[reason]))
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
