"""Finite restart model for AudioCaptureEngine and FirstBufferWatchdog.

A node is the state after one successful start and zero or one fresh
buffers, before checking the first deadline. We model no further input on
that graph. Repeated healthy callbacks and old timers are outside this
progress question. See README for the abstraction and source locations.
"""

from collections import deque
from dataclasses import dataclass, replace
from functools import lru_cache


@dataclass(frozen=True)
class State:
    delivered: bool = True  # Both generation counters start at zero.
    first: int = 0
    stall: int = 0
    changes: int = 0


def start(s, arrival, arm_before=False):
    # ingest credits startGeneration at callback time. Until arm runs,
    # this can still name the previous graph. Only a new credit clears
    # watchdogRestarts, even if an old graph already received a packet.
    if arrival == "during" and not arm_before and not s.delivered:
        s = replace(s, first=0)
    credited = arrival == "after" or (arm_before and arrival == "during")
    return replace(s, delivered=credited, first=0 if credited else s.first)


def rebuilds(s, allow_changes, reset_stalls=False):
    # The next event is either a stopped current graph with a config
    # notification, or the timeout on a graph which has fallen silent.
    if allow_changes and s.changes < 5:
        yield "configuration", replace(s, changes=s.changes + 1)
    if not s.delivered and s.first < 2:
        yield "first timeout", replace(s, first=s.first + 1)
    if s.delivered and s.stall < 2:
        yield "stall", replace(s, stall=0 if reset_stalls else s.stall + 1)


def explore(arrivals, changes, *, arm_before=False, reset_stalls=False):
    queue = deque()
    traces, edges = {}, {}
    for arrival in arrivals:
        s = start(State(), arrival, arm_before)
        if s not in traces:
            traces[s] = ("start/" + arrival,)
            queue.append(s)
    while queue:
        s = queue.popleft()
        if not (0 <= s.first <= 2 and 0 <= s.stall <= 2 and 0 <= s.changes <= 5):
            raise AssertionError(s)
        if s.delivered and s.first != 0:
            raise AssertionError("current generation should clear first-buffer restarts")
        edges[s] = []
        for reason, ready in rebuilds(s, changes, reset_stalls):
            for arrival in arrivals:
                dest = start(ready, arrival, arm_before)
                step = reason + "/" + arrival
                edges[s].append((step, dest))
                if dest not in traces:
                    traces[dest] = traces[s] + (step,)
                    queue.append(dest)
    return edges, traces


def cycle(edges, traces):
    # The shortest path to each reachable state is known. Search for
    # the shortest nonempty return path from each state, including loops
    # whose preceding path does not start with the violating input.
    best = None
    for root, prefix in traces.items():
        seen = {root}
        pending = deque([(root, ())])
        while pending:
            state, steps = pending.popleft()
            for step, dest in edges[state]:
                path = steps + (step,)
                if dest == root and (best is None or len(prefix + path) < len(best[0] + best[1])):
                    best = prefix, path
                if dest not in seen:
                    seen.add(dest)
                    pending.append((dest, path))
    return best


def check_progress(label, arrivals, changes, bound, **options):
    edges, traces = explore(arrivals, changes, **options)
    loop = cycle(edges, traces)
    if loop:
        raise AssertionError((label, loop))

    @lru_cache(None)
    def longest(state):
        return 1 + max((longest(dest) for _, dest in edges[state]), default=0)

    maximum = max(longest(s) for s in edges)
    if maximum != bound:
        raise AssertionError((label, maximum, bound))
    print(f"PASS {label}: {len(edges)} states, {sum(map(len, edges.values()))} transitions, {maximum} starts")


def main():
    usual = ("none", "after")
    all_times = usual + ("during",)
    check_progress("no microphone callbacks", ("none",), False, 3)
    check_progress("one timely callback per graph", ("after",), False, 3)
    check_progress("first and stall timers", usual, False, 9)
    check_progress("timers and route changes", usual, True, 24)
    check_progress("credit early input to the new generation", all_times, True, 24, arm_before=True)

    faulty = cycle(*explore(("after",), False, reset_stalls=True))
    if not faulty:
        raise AssertionError("replenished stall budget was missed")
    print("PASS watchdog control: clearing the stall budget permits a cycle")

    edges, paths = explore(all_times, True)
    print(f"Watchdog with early delivery: {len(edges)} states, {sum(map(len, edges.values()))} transitions")
    loop = cycle(edges, paths)
    if loop:
        prefix, repeat = loop
        print("FAIL watchdog credit: " + " -> ".join(prefix) + ", repeat " + " -> ".join(repeat))
        early = cycle(*explore(("during",), False))
        if early:
            print("Watchdog native replay: " + " -> ".join(early[0]) + ", repeat " + " -> ".join(early[1]))
        return 1
    print("PASS watchdog credit: no repeated restart state")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
