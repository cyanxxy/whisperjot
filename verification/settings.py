"""Two independent assignments racing through Windows JsonDocumentFile.Update.

A successful CompareExchange publishes one new immutable snapshot. The write
gate serializes reading the latest snapshot and replacing the file. The two
bits denote changes to distinct fields, each assigned once. This excludes the
unread-document path, exceptions and process exit before both writers finish.
"""

from dataclasses import dataclass, replace
from graphlib import TopologicalSorter


@dataclass(frozen=True)
class Writers:
    memory: int = 0
    disk: int = 0
    jobs: tuple = (("load", 0), ("load", 0))

    def advance(self, index, phase, value=0, **changes):
        jobs = list(self.jobs)
        jobs[index] = (phase, value)
        return replace(self, jobs=tuple(jobs), **changes)


def moves(state, *, compare=True, latest=True, assigned=(1, 2)):
    for i, (phase, seen) in enumerate(state.jobs):
        if phase == "load":
            yield f"{i} load", state.advance(i, "compare", state.memory)
        elif phase == "compare":
            if compare and state.memory != seen:
                yield f"{i} retry", state.advance(i, "load")
            else:
                changed = seen | assigned[i]
                yield f"{i} publish", state.advance(i, "wait", changed, memory=changed)
        elif phase == "wait" and state.jobs[1 - i][0] not in ("read", "write", "release"):
            yield f"{i} enter gate", state.advance(i, "read", seen)
        elif phase == "read":
            yield f"{i} read latest", state.advance(i, "write", state.memory if latest else seen)
        elif phase == "write":
            yield f"{i} replace file", state.advance(i, "release", disk=seen)
        elif phase == "release":
            yield f"{i} release gate", state.advance(i, "done")


def verify(explore, require, **mutations):
    graph = TopologicalSorter()
    terminals = set()

    def successors(state):
        options = list(moves(state, **mutations))
        if not options:
            require(state.jobs == (("done", 0), ("done", 0)), "settings writer wedged")
            require(state.memory == state.disk == 3, "missing setting after both returns")
            terminals.add(state)
        for action, target in options:
            require(state.memory & target.memory == state.memory, f"{action} lost a published change")
            require(state.disk & target.disk == state.disk, f"{action} rolled back the file")
            graph.add(target, state)
            yield action, target

    states, edges = explore(Writers(), successors)
    graph.prepare()
    require(len(terminals) == 1, "disagreement on final settings")
    return f"{len(states)} states, {edges} edges, one durable result"
