"""Finite HUD interaction model. Supply every reachable edge to the Swift replay."""

from collections import deque
from dataclasses import dataclass, replace

PROCESSING = ("finalizing", "transcribing", "inserting")


@dataclass(frozen=True)
class Frame:
    session: str = "rest"
    waiting: bool = False
    notice: bool = False
    slow: bool = False
    preview: str = "empty"

    def display(self):
        if self.notice or self.waiting:
            return "lockedNotice" if self.session == "locked" else "notice"
        if self.session in ("warming", "held"):
            return "held"
        if self.session in PROCESSING:
            return "slow" if self.slow else "processing"
        return self.session


def transitions(frame):
    stage = frame.session
    if stage in ("rest", "success", "error"):
        yield "A", Frame("warming")
        yield "B", Frame("warming", waiting=True)
    if stage in ("success", "error"):
        yield "D", Frame()
    if stage == "warming":
        yield "R", replace(frame, session="held")
    if stage in ("held", "locked"):
        if frame.waiting:
            yield "H", replace(frame, waiting=False, notice=False)
        if stage == "held":
            yield "L", replace(frame, session="locked", notice=False)
        if not frame.waiting:
            yield "N", replace(frame, notice=True)
        if frame.notice:
            yield "D", replace(frame, notice=False)
    if stage in ("warming", "held", "locked"):
        yield "F", Frame("finalizing")
        if frame.display() in ("locked", "lockedNotice"):
            yield "X", Frame("finalizing")
    if stage in ("warming", "held", "locked", "finalizing", "transcribing"):
        yield "C", Frame()
    if stage in PROCESSING:
        if not frame.slow:
            yield "S", replace(frame, slow=True)
        # A late preview, a correction and a clear can race the slow callback.
        for event, preview in (("V", "live"), ("K", "correction"), ("E", "empty")):
            yield event, replace(frame, preview=preview)
    if stage in ("finalizing", "transcribing"):
        yield "Z", Frame("error")
    if stage == "finalizing":
        yield "T", replace(frame, session="transcribing")
    if stage == "transcribing":
        yield "I", replace(frame, session="inserting")
    if stage == "inserting":
        yield "U", Frame("success")


def enumerate_edges():
    paths = {Frame(): ""}
    queue = deque(paths)
    cases = []
    missing = []
    while queue:
        origin = queue.popleft()
        if origin.session == "locked" and origin.display() not in ("locked", "lockedNotice"):
            missing.append(paths[origin])
        for action, target in transitions(origin):
            trace = paths[origin] + action
            cases.append((origin, trace, target))
            if target not in paths:
                paths[target] = trace
                queue.append(target)
    if (len(paths), len(cases)) != (29, 145):
        raise AssertionError("review the reachable control graph and trace set")
    return paths, cases, missing


if __name__ == "__main__":
    paths, cases, missing = enumerate_edges()
    print(f"Mac pill relation: {len(paths)} frames, {len(cases)} edges")
    for trace in missing:
        print(f"FAIL Mac locked without Stop: {trace}")
    raise SystemExit(int(bool(missing)))
