"""Finite presentation relations for a delivered result and its pending notices."""

from collections import deque
import os


def notice_graph(*, prioritize=True, cover=False, stale=False):
    # The two warning reasons are independent of the newest background
    # completion. Offers can repeat, including during another warning.
    paths = {("result", (), ""): ()}
    pending = deque(paths)
    issues = {}
    edges = 0
    reasons = ("partial", "gap")
    while pending:
        state = pending.popleft()
        shown, warnings, held = state
        for action in ("drained", "blocked", "recovered", "success", "dismiss", *reasons):
            visible, waiting, slot = state
            owed = warnings
            if action == "success":
                if slot == "blocked" and not stale:
                    slot = ""
            else:
                if action == "dismiss":
                    visible = ""
                elif action in reasons:
                    if action not in warnings:
                        waiting = owed = warnings + (action,)
                else:
                    slot = action
                    if not prioritize:
                        waiting = ()
                if not visible or cover:
                    if waiting:
                        visible, waiting = waiting[0], waiting[1:]
                    else:
                        visible, slot = slot, ""
            trace = paths[state] + (action,)
            if owed and (not shown or action == "dismiss"):
                if visible != owed[0]:
                    issues.setdefault("warning bypassed", trace)
                owed = owed[1:]
            if waiting != owed:
                issues.setdefault("warning overwritten", trace)
            if shown == "result" and action != "dismiss" and visible != "result":
                issues.setdefault("result overwritten", trace)
            if action == "success" and slot == "blocked":
                issues.setdefault("stale service warning", trace)
            target = (visible, waiting, slot)
            edges += 1
            if target not in paths:
                paths[target] = trace
                pending.append(target)
    return (len(paths), edges), issues


def windows():
    counts, issues = notice_graph()
    if ("warning overwritten" not in notice_graph(prioritize=False)[1]
            or "result overwritten" not in notice_graph(cover=True)[1]
            or "stale service warning" not in notice_graph(stale=True)[1]):
        raise RuntimeError("review the presentation controls")
    print(f"Windows notice graph: {counts[0]} states and {counts[1]} edges")
    for name, path in issues.items():
        print(f"FAIL held notice {name}: {' → '.join(path)}")
    return issues


def mac():
    rows = [line.split("|") for line in os.environ["JOT_PILL_CASES"].splitlines() if line.startswith("notice|")]
    if len(rows) != 12:
        raise ValueError("review Mac notice scripts")
    missing = []
    for _, why, outcome, other, displayed in rows:
        marker = "missing" if why == "modelStoppedEarly" else "dropped out"
        if marker not in displayed:
            missing.append((why, outcome, other))
        elif displayed.count(marker) != 1:
            raise RuntimeError(f"duplicate warning for {outcome}")
    return missing


def failed_writes(lines):
    # The probe compiles SystemPasteboard's write methods against a board
    # that can refuse a write after it accepted the promised provider.
    observations = [line.split("|") for line in lines if line.startswith("board|")]
    if {(a, d) for _, a, d, *_ in observations} != {(a, d) for a in ("true", "false") for d in ("true", "false")}:
        raise ValueError("review Mac clipboard probe coverage")
    return [row for row in observations if row[3] != row[1] or row[4] != str(int(row[1] == "true")) or row[5] != "1"]


def main():
    issues = windows()
    dropped = mac()
    if dropped:
        print(f"FAIL Mac pending notices: {len(dropped)} of 12 lost, first {dropped[0]}")
    failures = failed_writes(os.environ["JOT_PILL_CASES"].splitlines())
    if failures:
        print(f"FAIL clipboard receipts: {failures}")
    else:
        print("PASS four Mac clipboard write receipts")
    return int(bool(issues or dropped or failures))


if __name__ == "__main__":
    raise SystemExit(main())
