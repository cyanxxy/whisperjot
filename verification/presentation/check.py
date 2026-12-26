"""Finite presentation relations for a delivered result and its pending notices."""

from collections import deque
from itertools import product
import os


def notice_graph(*, prioritize=False, cover=False, stale=False):
    # One result is visible. The user can receive background completions
    # while it is visible or dismiss it. A missing-words warning is owed
    # until shown. No additional foreground dictation starts in this model.
    paths = {("result", "", False, False): ()}
    pending = deque(paths)
    issues = {}
    edges = 0
    while pending:
        state = pending.popleft()
        shown, held, offered, owed = state
        actions = ["drained", "blocked", "recovered", "success", "dismiss"]
        if not offered:
            actions.append("partial")
        for action in actions:
            visible, slot, seen, debt = state
            if action == "success":
                if slot == "blocked" and not stale:
                    slot = ""
            elif action == "dismiss":
                visible, slot = held, ""
            else:
                if action == "partial":
                    seen = debt = True
                if not shown or cover:
                    visible, slot = action, ""
                elif not prioritize or held != "partial":
                    slot = action
            if visible == "partial":
                debt = False
            trace = paths[state] + (action,)
            if debt and slot != "partial":
                issues.setdefault("warning overwritten", trace)
            if shown == "result" and action != "dismiss" and visible != "result":
                issues.setdefault("result overwritten", trace)
            if action == "success" and slot == "blocked":
                issues.setdefault("stale service warning", trace)
            target = (visible, slot, seen, debt)
            edges += 1
            if target not in paths:
                paths[target] = trace
                pending.append(target)
    return (len(paths), edges), issues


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


def delivery(*, check_write=False):
    # One clipboard fallback, no competing process. A prior write for a
    # paste may already have put the words there. On a refusal Mac clears
    # first. Windows keeps existing text when it cannot open the clipboard.
    cases = []
    for platform, prior, accepted in product(("Mac", "Windows"), (False, True), (False, True)):
        present = accepted or (platform == "Windows" and prior)
        copied = accepted if check_write else True
        if copied and not present:
            cases.append((platform, prior, accepted))
    return cases


def main():
    counts, issues = notice_graph()
    if (notice_graph(prioritize=True)[1]
            or "result overwritten" not in notice_graph(cover=True)[1]
            or "stale service warning" not in notice_graph(stale=True)[1]
            or delivery(check_write=True)):
        raise RuntimeError("review the presentation controls")
    print(f"Windows notice graph: {counts[0]} states and {counts[1]} edges")
    for name, path in issues.items():
        print(f"FAIL held notice {name}: {' → '.join(path)}")
    dropped = mac()
    if dropped:
        print(f"FAIL Mac pending notices: {len(dropped)} of 12 lost, first {dropped[0]}")
    lies = delivery()
    if lies:
        print(f"FAIL clipboard success without text: {len(lies)} of 8 fallback states")
    return int(bool(issues or dropped or lies))


if __name__ == "__main__":
    raise SystemExit(main())
