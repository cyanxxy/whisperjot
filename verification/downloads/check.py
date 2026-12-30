"""Finite models for progress ownership and range-loop liveness."""

from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Item:
    attempt: int = 0
    active: bool = False
    progress: int = 0
    error: bool = False


def ownership(windows, *, ignore_identity=False, keep_progress=False, duplicate=False):
    # At most two attempts per item. One callback from either attempt can
    # arrive at any time after that attempt began. 1/2 label the sender,
    # independent of its reported fraction.
    initial = (Item(), Item())
    paths = {initial: ()}
    pending = deque(paths)
    faults = {}
    edges = 0
    while pending:
        pair = pending.popleft()
        for index, item in enumerate(pair):
            choices = []
            if item.attempt < 2:
                start = Item(item.attempt + 1, True)
                choices.append(("start", start if duplicate or not item.active else item))
            if item.active:
                for failed in (False, True):
                    choices.append(("fail" if failed else "complete",
                                    Item(item.attempt, False, item.progress if keep_progress else 0, failed)))
            elif item.error and not windows:
                choices.append(("clear", replace(item, error=False)))
            for origin in range(1, item.attempt + 1):
                accept = item.active and (ignore_identity or origin == item.attempt)
                choices.append((f"progress {origin}", replace(item, progress=origin) if accept else item))
            for action, updated in choices:
                edges += 1
                trace = paths[pair] + (f"{index}:{action}",)
                if action == "start" and item.active and updated != item:
                    faults.setdefault("duplicate download", trace)
                if not updated.active and updated.progress:
                    faults.setdefault("idle progress", trace)
                if updated.active and updated.progress not in (0, updated.attempt):
                    faults.setdefault("stale progress", trace)
                if updated.active and updated.error:
                    faults.setdefault("stale error", trace)
                target = (pair[0], updated) if index else (updated, pair[1])
                if target not in paths:
                    paths[target] = trace
                    pending.append(target)
    return len(paths), edges, faults


def step(state, action, truncate):
    # Four equal units, a successful transfer and a three-strike limit.
    # Short or empty HTTP 200 replies preserve the partial. The negative
    # control restores truncation before validation and accepts short bodies.
    have, errors, route = state
    if action == "P":
        return have + 1, 0, "cdn"
    if action == "F":
        return 4, 0, "cdn"
    if truncate and action == "S":
        return 1, 0, "cdn"
    if truncate and action == "E":
        return 0, errors + 1, "origin"
    return have, errors + 1, "origin"


def transfer(alphabet, *, truncate=False):
    paths = {(0, 0, "origin"): ""}
    pending = deque(paths)
    successors = {}
    while pending:
        q = pending.popleft()
        successors[q] = []
        if q[0] == 4 or q[1] == 3:
            continue
        for action in alphabet:
            child = step(q, action, truncate)
            if not (0 <= child[0] <= 4 and 0 <= child[1] <= 3):
                raise RuntimeError(f"invalid state {child}")
            successors[q].append((action, child))
            if child not in paths:
                paths[child] = paths[q] + action
                pending.append(child)
    # A return to exactly the same nonterminal state can repeat forever.
    cycles = []
    for initial in paths:
        queue = deque([(initial, "")])
        seen = {initial}
        while queue:
            node, trace = queue.popleft()
            for action, target in successors[node]:
                if target == initial:
                    cycles.append((paths[initial], trace + action))
                elif target not in seen:
                    queue.append((target, trace + action))
                    seen.add(target)
    return len(paths), sum(map(len, successors.values())), cycles


def main():
    if "duplicate download" not in ownership(True, duplicate=True)[2]:
        raise RuntimeError("duplicate start control failed")
    if "idle progress" not in ownership(True, keep_progress=True)[2]:
        raise RuntimeError("idle progress control failed")
    for alphabet in ("PFNS", "PFNE"):
        if not transfer(alphabet, truncate=True)[2]:
            raise RuntimeError(f"missing repeated response control: {alphabet}")
    failed = False
    for windows, platform in [(False, "Mac"), (True, "Windows")]:
        if "stale progress" not in ownership(windows, ignore_identity=True)[2]:
            raise RuntimeError(f"{platform} progress ownership control failed")
        states, edges, faults = ownership(windows)
        print(f"{platform} ownership: {states} states, {edges} edges")
        for reason, trace in faults.items():
            print(f"FAIL {platform} download {reason}: {' → '.join(trace)}")
            failed = True
        ordinary = transfer("PFN")
        if ordinary[2]:
            raise RuntimeError("an advancing or failed range cycle should terminate")
        print(f"PASS {platform} advancing responses: {ordinary[0]} states, {ordinary[1]} edges, no cycle")
        for alphabet in ("PFNS", "PFNE", "PFNSE"):
            states, edges, cycles = transfer(alphabet)
            if cycles:
                prefix, repeat = min(cycles, key=lambda x: (len(x[1]), len(x[0])))
                print(f"FAIL {platform} download cycle: {alphabet}, {states} states, {edges} edges, start {prefix}, repeat {repeat}")
                failed = True
            else:
                print(f"PASS {platform} {alphabet}: {states} states, {edges} edges, no cycle")
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
