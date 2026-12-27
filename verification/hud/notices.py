"""Finite HUD scheduler. A warning remains owed until its first display."""

from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Pill:
    visible: str = "idle"
    warnings: str = ""
    learned: bool = False
    background: bool = False

    def drain(self):
        if self.visible != "idle":
            return self
        if self.warnings:
            return replace(self, visible=self.warnings[0], warnings=self.warnings[1:])
        if self.learned:
            return replace(self, visible="learned", learned=False)
        if self.background:
            return replace(self, visible="background", background=False)
        return self

    def pending(self):
        return list(self.warnings) + ["learned"] * self.learned + ["background"] * self.background

    def snapshot(self):
        return ",".join([self.visible] + self.pending())


def steps(p):
    yield "N", replace(p, background=True).drain()
    yield "L", replace(p, learned=True).drain()
    if p.visible == "locked":
        yield "C", replace(p, visible="idle").drain()
        yield "F", replace(p, visible="inserting")
    elif p.visible == "inserting":
        # Lowercase means the terminal frame waits for the correction animation.
        for event in "PMGpmg":
            reason = event.upper()
            add = reason in "MG" and reason not in p.warnings
            yield event, replace(p, visible="hold" if event.islower() else "result",
                                 warnings=p.warnings + (reason if add else ""))
    else:
        yield "B", replace(p, visible="locked")
        if p.visible == "hold":
            yield "H", replace(p, visible="result")
        elif p.visible != "idle":
            yield "D", replace(p, visible="idle").drain()


def graph():
    paths = {Pill(): ""}
    queue = deque(paths)
    while queue:
        p = queue.popleft()
        for event, after in steps(p):
            trace = paths[p] + event
            # Account separately for the existing debt and any new offer.
            owed = set(p.warnings)
            if event.upper() in ("M", "G"):
                owed.add(event.upper())
            if event in ("C", "D") and p.warnings:
                if after.visible != p.warnings[0]:
                    raise AssertionError(f"older warning bypassed: {trace}")
                owed.remove(after.visible)
            if set(after.warnings) != owed or len(after.warnings) != len(owed):
                raise AssertionError(f"lost or repeated warning: {trace}")
            if event in ("N", "L") and p.visible != "idle" and p.visible != after.visible:
                raise AssertionError(f"covered foreground: {trace}")
            if after not in paths:
                paths[after] = trace
                queue.append(after)
            yield p, trace, after


def checked_graph():
    edges = list(graph())
    states = {before for before, _, _ in edges}
    if (len(states), len(edges)) != (105, 499):
        raise AssertionError("review the reachable notice graph and trace set")
    return edges


def replay():
    # Finish any active work without adding new notices. Observing the full
    # suffix makes a silently overwritten slot fail before a later offer.
    for before, trace, p in checked_graph():
        suffix = {"locked": "C", "inserting": "PD", "hold": "HD", "idle": ""}.get(p.visible, "D")
        expected = [p.visible]
        if suffix:
            if len(suffix) == 2:
                expected.append("result")
            expected.extend(p.pending())
            expected.append("idle")
            suffix += "D" * len(p.pending())
        yield f"{trace} {before.snapshot()} {p.snapshot()} {suffix or '-'} {','.join(expected)}"


if __name__ == "__main__":
    edges = checked_graph()
    print(f"Mac notices: {len({s for s, _, _ in edges})} states, {len(edges)} edges")
