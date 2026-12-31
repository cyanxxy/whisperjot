"""Every order of one saved recording and up to two dictations on one runtime.

Models LocalTurn.swift: the turn, the native call inside the runtime and the
request waiting for it are separate, because a request can end first.
Run from the repository root: python3 -m verification.turn.check
"""

from collections import deque
from dataclasses import dataclass, replace
from graphlib import CycleError, TopologicalSorter

SAVED = 0
OVER = {"answered", "partial", "spent", "failed", "cancelled", "gone", "set aside", "deferred"}


@dataclass(frozen=True)
class Request:
    # new, waiting, granted, running, returned:<ending>, then one of OVER.
    phase: str = "new"
    run: int = 0          # Restarts are new runs. An old call may still be inside.
    stopped: bool = False  # A dictation arrived during this run.
    cancelled: bool = False


@dataclass(frozen=True)
class World:
    requests: tuple
    turn: tuple = ()      # (request, run) or empty.
    waiting: tuple = ()
    inside: frozenset = frozenset()
    row: str = "here"     # here, deleted, switched
    checked: bool = False  # Only used by the split-registration control.


class Violation(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Violation(reason)


def update(w, i, **changes):
    requests = list(w.requests)
    requests[i] = replace(requests[i], **changes)
    return replace(w, requests=tuple(requests))


def leave(w, holder, resume_early):
    if w.turn != holder:
        return w
    w = replace(w, turn=())
    if not w.waiting:
        return w
    order = sorted(w.waiting, key=lambda i: (i == SAVED) != resume_early)
    nxt = order[0]
    w = replace(w, waiting=tuple(i for i in w.waiting if i != nxt), turn=(nxt, w.requests[nxt].run))
    return update(w, nxt, phase="granted")


def enter(w, i, bug):
    r = w.requests[i]
    if not w.turn:
        return update(replace(w, turn=(i, r.run)), i, phase="granted")
    if i != SAVED and w.turn[0] == SAVED and bug != "no turn":
        # The run holding the turn, not a later one still waiting for it.
        if w.requests[SAVED].run == w.turn[1] and w.requests[SAVED].phase not in OVER:
            w = update(w, SAVED, stopped=True)
    return update(replace(w, waiting=w.waiting + (i,)), i, phase="waiting")


def start(w, i, bug):
    """The turn is ours: look again, then enter the runtime."""
    r = w.requests[i]
    holder = (i, r.run)
    if r.cancelled:
        return leave(update(w, i, phase="cancelled"), holder, bug == "resume after the first")
    if i == SAVED and w.row != "here" and bug != "no second look":
        phase = "gone" if w.row == "deleted" else "set aside"
        return leave(update(w, i, phase=phase), holder, bug == "resume after the first")
    if r.stopped:
        return leave(update(w, i, phase="returned:cancelled"), holder, bug == "resume after the first")
    require(i != SAVED or w.row == "here", f"decoded a {w.row} recording")
    require(i != SAVED or not any(w.waiting), "started a saved recording ahead of a dictation")
    return update(replace(w, inside=w.inside | {holder}), i, phase="running")


def moves(w, faults, bug):
    early = bug == "resume after the first"
    for i, r in enumerate(w.requests):
        name = "saved" if i == SAVED else f"dictation {i}"
        if r.phase == "new":
            if i == SAVED and bug == "check, then register":
                if not w.turn and not w.checked:
                    yield f"{name} finds nobody waiting", replace(w, checked=True)
                elif w.checked:
                    # Registers on what it saw, whoever arrived since.
                    yield f"{name} registers", update(replace(w, turn=(i, r.run), checked=False), i, phase="granted")
                    continue
            if not (i == SAVED and w.checked):
                yield f"{name} asks", enter(w, i, bug)
        elif r.phase == "granted":
            yield f"{name} starts", start(w, i, bug)
        elif r.phase.startswith("returned:"):
            ending = r.phase.split(":")[1]
            if ending == "complete":
                yield f"{name} is answered", update(w, i, phase="answered")
            elif r.stopped and bug == "cancellation is a failure":
                yield f"{name} is classified", update(w, i, phase="spent")
            elif r.stopped and ending == "partial" and bug == "keep the fragment":
                yield f"{name} keeps a fragment", update(w, i, phase="partial")
            elif r.stopped and (not r.cancelled or bug == "restart a cancelled request"):
                again = update(w, i, run=r.run + 1, stopped=False)
                yield f"{name} asks again", enter(again, i, bug)
            elif r.cancelled:
                yield f"{name} is cancelled", update(w, i, phase="cancelled")
            elif ending == "partial":
                yield f"{name} is partial", update(w, i, phase="partial")
            elif i != SAVED and ending == "timeout" and bug == "send twice" and r.run == 0:
                yield f"{name} is sent twice", enter(update(w, i, run=1), i, bug)
            else:
                yield f"{name} fails", update(w, i, phase="spent" if i == SAVED else "failed")
        if faults and r.phase in ("waiting", "granted", "running") and not r.cancelled:
            # withDeadline returns at once. Only the native call can free the turn.
            ended = replace(w, waiting=tuple(j for j in w.waiting if j != i))
            if i == SAVED and r.phase != "running" and bug != "unbounded admission":
                # The grant can race with the timer. Until native entry we
                # can release our own grant, never a previous run's turn.
                late = update(ended, i, phase="spent" if bug == "bill the wait" else "deferred")
                owner = w.turn if bug == "release the stalled owner" else (i, r.run)
                yield "admission expires", leave(late, owner, early)
            if r.phase == "running" or (r.phase == "waiting" and i != SAVED):
                late = update(ended, i, phase="returned:timeout")
                if bug == "free the turn at the deadline":
                    late = leave(late, (i, r.run), early)
                yield f"{name} runs out of time", late
            done = "granted" if r.phase == "granted" else "returned:cancelled"
            yield f"{name} is cancelled by its caller", update(ended, i, phase=done, cancelled=True)
    for i, run in sorted(w.inside):
        r = w.requests[i]
        live = r.phase == "running" and r.run == run
        told = not live or r.stopped
        endings = ["complete"] + (["cancelled"] if told else [])
        if faults:
            endings += ["partial", "failed"]
        for ending in endings:
            back = replace(w, inside=w.inside - {(i, run)})
            if live:
                back = update(back, i, phase=f"returned:{ending}")
            yield f"call {i}.{run} returns {ending}", leave(back, (i, run), early)
    if faults and w.row == "here":
        yield "delete the row", replace(w, row="deleted")
        yield "switch service", replace(w, row="switched")


def check(w):
    require(len(w.inside) <= 1, "two native calls at once")
    if w.turn and w.turn[0] == SAVED and any(w.waiting) and w.requests[SAVED].run == w.turn[1]:
        r = w.requests[SAVED]
        require(r.stopped or r.phase not in ("granted", "running"), "a dictation waits for a run nobody stopped")
    saved = w.requests[SAVED]
    require(not (saved.stopped and saved.phase == "spent"), "giving way was counted as a failure")
    require(not (saved.stopped and saved.phase == "partial"), "kept the words of an interrupted run")
    require(not (saved.cancelled and saved.run and saved.phase in ("waiting", "running") and not saved.stopped),
            "restarted a cancelled request")
    require(all(r.run == 0 for r in w.requests[1:]), "a dictation was sent twice")
    require(bool(w.turn) or not w.waiting, "somebody waits for a free runtime")


def explore(dictations, faults, bug=None):
    first = World(requests=(Request(),) * (dictations + 1))
    paths, pending, graph, endings = {first: ()}, deque([first]), TopologicalSorter(), set()
    while pending:
        world = pending.popleft()
        try:
            check(world)
            busy = False
            bounded = False
            for action, target in moves(world, faults, bug):
                if action == "admission expires":
                    bounded = True
                    require(target.requests[SAVED].phase == "deferred", "waiting spent an attempt")
                    require(SAVED not in target.waiting, "expired waiter remained queued")
                    if SAVED in world.waiting:
                        require(target.turn == world.turn and target.inside == world.inside, "released another turn")
                    else:
                        require(target.turn != world.turn, "an unused grant blocked the runtime")
                busy |= action not in ("delete the row", "switch service")
                graph.add(target, world)
                if target not in paths:
                    paths[target] = paths[world] + (action,)
                    pending.append(target)
            # This transition must be available even when a native call
            # never returns. Checking terminal states alone misses that case.
            if faults and SAVED in world.waiting:
                require(bounded, "a stalled owner can trap the queue")
            if not busy:
                require(not world.turn and not world.inside and not world.waiting, "stuck")
                require(all(r.phase in OVER for r in world.requests), "a request never ended")
                if not faults:
                    require(all(r.phase == "answered" for r in world.requests), "words were not returned")
                endings.add(world.requests[SAVED].phase)
        except Violation as error:
            raise Violation(" → ".join((*paths[world], str(error)))) from error
    try:
        graph.prepare()
    except CycleError as error:
        raise Violation("the saved recording can restart without a new dictation") from error
    return len(paths), endings


CONTROLS = {
    "no turn": "a dictation waits for a run nobody stopped",
    "check, then register": "a dictation waits for a run nobody stopped",
    "cancellation is a failure": "giving way was counted as a failure",
    "resume after the first": "a dictation waits for a run nobody stopped",
    "free the turn at the deadline": "two native calls at once",
    "keep the fragment": "kept the words of an interrupted run",
    "no second look": "decoded a deleted recording",
    "restart a cancelled request": "restarted a cancelled request",
    "send twice": "a dictation was sent twice",
    "unbounded admission": "a stalled owner can trap the queue",
    "release the stalled owner": "released another turn",
    "bill the wait": "waiting spent an attempt",
}


def main():
    for dictations in range(3):
        for faults in (False, True):
            states, endings = explore(dictations, faults)
            expected = ({"answered", "partial", "spent", "cancelled", "gone", "set aside", "deferred"}
                        if faults else {"answered"})
            require(endings == expected, f"missing or unexpected endings {endings ^ expected}")
            print(f"{dictations} dictations, {'with' if faults else 'no'} faults: {states} states")
    for bug, reason in CONTROLS.items():
        try:
            explore(2, True, bug)
        except Violation as error:
            require(str(error).endswith(reason), f"{bug}: wrong counterexample {error}")
            print(f"control, {bug}: {error}")
        else:
            raise Violation(f"control accepted: {bug}")


if __name__ == "__main__":
    main()
