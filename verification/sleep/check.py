"""Finite sleep schedules from an active session through delivery."""

from collections import Counter, deque
from dataclasses import dataclass, replace
from itertools import product
import os


@dataclass(frozen=True)
class Session:
    lock_posted: bool = False
    refreshed: bool = False
    awake: bool = False
    resumed: bool = False
    owner: tuple = ()
    phase: str = "recording"
    copy_only: bool = False
    stops: int = 0
    requests: int = 0
    output: str = ""


def moves(q, locked, still_held, lock_first, drop_copy, repeat_stop):
    def post(event):
        return q.owner + (event,)

    # WorkstationEvents has delivered the lock/sleep notification and
    # Refresh has posted to the hook thread. The two threads race to post
    # to the coordinator. A later wake refresh is FIFO behind the first.
    if not q.lock_posted:
        yield "post lock", replace(q, lock_posted=True, owner=post("lock"))
    if not q.refreshed and (q.lock_posted or not lock_first):
        release = not locked and not still_held
        yield "refresh hook", replace(q, refreshed=True, owner=post("release") if release else q.owner)
    if q.lock_posted and not q.awake:
        yield "wake", replace(q, awake=True)
    if q.awake and q.refreshed and not q.resumed:
        release = not locked and still_held
        yield "refresh after wake", replace(q, resumed=True, owner=post("release") if release else q.owner)

    # Each worker completion is posted once. Separate the posting from
    # owner dispatch so a lock already in the queue cannot be overtaken.
    if q.phase == "stopping":
        yield "finish capture", replace(q, phase="stopped", owner=post("saved"))
    if q.phase == "waiting":
        yield "receive text", replace(q, phase="ready", owner=post("answer"))
    if not q.owner:
        return
    event, *rest = q.owner
    next_q = replace(q, owner=tuple(rest))
    if event in ("lock", "release"):
        if q.phase == "recording" or repeat_stop:
            next_q = replace(next_q, phase="stopping", stops=q.stops + 1,
                             copy_only=event == "lock" and not drop_copy)
    elif event == "saved":
        next_q = replace(next_q, phase="waiting", requests=q.requests + 1)
    elif event == "answer":
        output = "typed" if q.awake and not q.copy_only else "copied"
        next_q = replace(next_q, phase="done", output=output)
    yield event, next_q


def explore(*, lock_first=False, drop_copy=False, repeat_stop=False):
    totals = Counter()
    witnesses = {}
    for locked, held in product((False, True), repeat=2):
        paths = {Session(): ()}
        pending = deque(paths)
        while pending:
            q = pending.popleft()
            totals["states"] += 1
            if q.stops > 1 or q.requests > q.stops:
                witnesses.setdefault("duplicate stop or request", paths[q])
                continue
            choices = list(moves(q, locked, held, lock_first, drop_copy, repeat_stop))
            if not choices:
                totals["terminal"] += 1
                if q.stops != 1 or q.requests != 1 or not q.output:
                    witnesses.setdefault("incomplete", paths[q])
                if q.output == "typed":
                    witnesses.setdefault("typed after wake", paths[q])
                if not q.copy_only:
                    witnesses.setdefault("lost copy-only", paths[q])
            for action, target in choices:
                totals["edges"] += 1
                if target not in paths:
                    paths[target] = paths[q] + (action,)
                    pending.append(target)
    return dict(totals), witnesses


def mac(defer=None, ignore_secure=False, return_after_switch=False):
    actions = {}
    for row in os.environ["JOT_SLEEP_RULE"].splitlines():
        start, end, effect = row.split()
        actions[start, end] = effect
    if len(actions) != 49:
        raise ValueError("missing Mac observer bindings")
    results = Counter()
    for phase, path, target in product(("held", "locked"), ("batch", "offline", "live", "fallback"),
                                       ("original", "changed", "secure")):
        results["cases"] += 1
        if actions[phase, phase] not in ("sleep", "finalize"):
            raise ValueError("revisit observer-to-coordinator binding")
        # A deferred recording is recovered to History without going to
        # the insertion ladder. Ordinary finalization offers every result.
        queued = actions[phase, phase] == "sleep" if defer is None else defer
        batch = not queued and path != "live"
        inserted = not queued and path != "offline" and (target != "secure" or ignore_secure)
        submit = inserted and (target == "original" or return_after_switch)
        results["batch"] += batch
        results["insertions"] += inserted
        results["returns"] += submit
        results["secure insertions"] += inserted and target == "secure"
        results["retargeted returns"] += submit and target == "changed"
        results["violations"] += batch or inserted
    return dict(results)


if __name__ == "__main__":
    counts, issues = explore()
    print("Windows sleep", counts)
    for reason, path in issues.items():
        print(f"FAIL Windows sleep {reason}: {' → '.join(path)}")
    if explore(lock_first=True)[1] or "typed after wake" not in explore(lock_first=True, drop_copy=True)[1]:
        raise RuntimeError("review the copy-only ordering control")
    if "duplicate stop or request" not in explore(repeat_stop=True)[1]:
        raise RuntimeError("review the duplicate-stop control")
    result = mac()
    if (mac(defer=True)["violations"] or result["secure insertions"] or result["retargeted returns"]
            or not mac(defer=False, ignore_secure=True)["secure insertions"]
            or not mac(defer=False, return_after_switch=True)["retargeted returns"]):
        raise RuntimeError("review the queue-on-sleep or insertion controls")
    if result.get("violations"):
        print("FAIL Mac sleep", result)
    raise SystemExit(int(bool(issues or result.get("violations"))))
