"""Extend the successful Windows settings writer model through live consumers."""

from collections import Counter, deque
from dataclasses import dataclass, replace
from graphlib import TopologicalSorter

from verification.settings import Writers, moves


@dataclass(frozen=True)
class Runtime:
    store: Writers = Writers()
    user_bit: int = 2
    published: tuple = (0, 0)
    callbacks: tuple = (0, 0)
    queued: tuple = ()
    hook: int = 0
    retention: int = 0


def put(pair, i, value):
    return (value, pair[1]) if i == 0 else (pair[0], value)


def steps(state, live, compare):
    for name, store in moves(state.store, compare=compare, assigned=(1, state.user_bit)):
        snapshots = state.published
        if store.memory != state.store.memory:
            i = next(i for i in range(2) if state.store.jobs[i][0] == "compare" and store.jobs[i][0] == "wait")
            snapshots = put(snapshots, i, store.memory)
        yield name, replace(state, store=store, published=snapshots)

    # After the file gate, each caller invokes Changed on its own thread.
    # Bit 0 is the automatic cleanup downgrade. The user first changes
    # a key (bit 1) and then changes retention (bit 2), serially.
    if state.user_bit == 2 and state.callbacks[1] == 2:
        yield "next UI edit", replace(state, store=state.store.advance(1, "load"), user_bit=4,
                                      published=put(state.published, 1, 0), callbacks=put(state.callbacks, 1, 0))
    for i, stage in enumerate(state.callbacks):
        if state.store.jobs[i][0] != "done":
            continue
        value = state.published[i]
        if live and stage == 0:
            # Delivery on the owner reads Current once. Other settings
            # callbacks cannot interleave the hook posts and retention update.
            current = state.store.memory
            yield f"{i} owner reads current", replace(
                state, callbacks=put(state.callbacks, i, 2),
                queued=state.queued + (current,), retention=current)
        elif stage == 0:
            # Negative control: the original unordered subscriber used the
            # event argument for both effects, on the writer's thread.
            yield f"{i} post hook", replace(state, callbacks=put(state.callbacks, i, 1),
                                            queued=state.queued + (value,))
        elif stage == 1:
            yield f"{i} set retention", replace(state, callbacks=put(state.callbacks, i, 2), retention=value)
    if state.queued:
        yield "hook consumes", replace(state, hook=state.queued[0], queued=state.queued[1:])


def explore(*, live=True, compare=True):
    graph = TopologicalSorter()
    initial = Runtime()
    paths = {initial: ()}
    queue = deque([initial])
    terminals = Counter()
    witnesses = {}
    edges = 0
    while queue:
        s = queue.popleft()
        options = list(steps(s, live, compare))
        if not options:
            if s.callbacks != (2, 2) or s.queued:
                raise RuntimeError("uncompleted writer")
            if s.store.disk != 7 or s.store.memory != 7:
                label = "persisted update missing"
            else:
                missed = [field for field, bit in (("hook", 2), ("retention", 4)) if not getattr(s, field) & bit]
                label = "+".join(missed) if missed else "consistent"
            terminals[label] += 1
            witnesses.setdefault(label, paths[s])
        for name, next_state in options:
            graph.add(next_state, s)
            edges += 1
            if next_state not in paths:
                paths[next_state] = paths[s] + (name,)
                queue.append(next_state)
    graph.prepare()
    return len(paths), edges, terminals, witnesses


def main():
    states, edges, totals, traces = explore()
    print(f"Settings consumers: {states} states, {edges} edges, terminal states {dict(totals)}")
    if not {"hook", "retention", "hook+retention"} <= set(explore(live=False)[2]):
        raise AssertionError("missed stale callback effects")
    if not explore(compare=False)[2]["persisted update missing"]:
        raise AssertionError("missed overwrite after stale read")
    print("PASS preference controls: stale callbacks diverge, blind writes lose updates")
    for outcome, trace in traces.items():
        if outcome != "consistent":
            print(f"FAIL stale settings {outcome}: " + " -> ".join(trace))
    return int(set(totals) != {"consistent"})


if __name__ == "__main__":
    raise SystemExit(main())
