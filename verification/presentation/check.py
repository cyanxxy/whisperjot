"""Finite presentation relations for a delivered result and its pending notices."""

from collections import deque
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


def failed_writes(lines):
    # The probe compiles SystemPasteboard's write methods against a board
    # that can refuse a write after it accepted the promised provider.
    observations = [line.split("|") for line in lines if line.startswith("board|")]
    if {(a, d) for _, a, d, *_ in observations} != {(a, d) for a in ("true", "false") for d in ("true", "false")}:
        raise ValueError("review Mac clipboard probe coverage")
    return [row for row in observations if row[3] != row[1] or row[4] != str(int(row[1] == "true")) or row[5] != "1"]


def main():
    counts, issues = notice_graph()
    if (notice_graph(prioritize=True)[1]
            or "result overwritten" not in notice_graph(cover=True)[1]
            or "stale service warning" not in notice_graph(stale=True)[1]):
        raise RuntimeError("review the presentation controls")
    print(f"Windows notice graph: {counts[0]} states and {counts[1]} edges")
    for name, path in issues.items():
        print(f"FAIL held notice {name}: {' → '.join(path)}")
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
