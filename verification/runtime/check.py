"""Finite models for runtime ownership and History attribution."""

from collections import deque
from dataclasses import dataclass, replace


def explore(initial, edges, faults):
    seen = {initial: ()}
    pending = deque(seen)
    failures = {}
    count = 0
    while pending:
        state = pending.popleft()
        for issue in faults(state):
            failures.setdefault(issue, seen[state])
        for action, target in edges(state):
            count += 1
            if target not in seen:
                seen[target] = seen[state] + (action,)
                pending.append(target)
    return (len(seen), count), failures


@dataclass(frozen=True)
class Runtime:
    model: str = ""
    holder: str = ""
    enabled: bool = True
    armed: bool = False


def runtime(*, rearm_busy=True, ignore_busy=False):
    # A and B are installed. One-shot timer delivery consumes the timer
    # unless the busy callback reschedules it. Acquisition, model choice
    # and entering native work are collapsed. Successful loads only.
    def moves(q):
        yield "change idle", replace(q, enabled=not q.enabled, armed=not q.enabled)
        if q.armed:
            unload = not q.holder or ignore_busy
            yield "timer", replace(q, model="" if unload else q.model, armed=not unload and rearm_busy)
        if not q.holder:
            for model in ("A", "B"):
                yield f"decode {model}", replace(q, model=model, holder=model)
                yield f"prewarm {model}", replace(q, model=model, armed=q.enabled)
                yield f"unload {model}", replace(q, model="" if q.model == model else q.model)
            yield "detect speech", replace(q, holder="detector")
        else:
            rearm = q.holder != "detector"
            yield "finish", replace(q, holder="", armed=q.enabled if rearm else q.armed)

    def errors(q):
        if q.holder in ("A", "B") and q.holder != q.model:
            yield "freed during active run"
        if q.model and q.enabled and not q.holder and not q.armed:
            yield "lost idle deadline"
        if not q.enabled and q.armed:
            yield "disabled timer armed"

    return explore(Runtime(), moves, errors)


@dataclass(frozen=True)
class Request:
    selected: str = "A"
    decoding: str = ""
    answered: bool = False
    saved: str = ""


def attribution(*, snapshot=True):
    # The receipt is written after the engine returns. A selection change
    # can occur before loading, during the run, or before the receipt.
    def moves(q):
        if q.saved:
            return
        for model in ("A", "B", "none"):
            if model != q.selected:
                yield f"select {model}", replace(q, selected=model)
        if not q.decoding and q.selected != "none":
            yield "load", replace(q, decoding=q.selected)
        elif q.decoding and not q.answered:
            yield "answer", replace(q, answered=True)
        elif q.answered:
            yield "record", replace(q, saved=q.decoding if snapshot else q.selected)

    def errors(q):
        if q.saved and q.saved != q.decoding:
            yield "model attribution"

    return explore(Request(), moves, errors)


if __name__ == "__main__":
    if "lost idle deadline" not in runtime(rearm_busy=False)[1]:
        raise RuntimeError("the missed-timer control did not fail")
    if "model attribution" not in attribution(snapshot=False)[1]:
        raise RuntimeError("the live-selection control did not fail")
    if "freed during active run" not in runtime(ignore_busy=True)[1]:
        raise RuntimeError("the active-session control did not fail")
    failed = False
    for name, run in [("Windows idle", runtime), ("model identity", attribution)]:
        counts, issues = run()
        print(f"{name}: {counts[0]} states and {counts[1]} edges")
        for issue, path in issues.items():
            failed = True
            print(f"FAIL runtime {issue}: {' → '.join(path)}")
    raise SystemExit(int(failed))
