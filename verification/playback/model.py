"""One detail sheet with two rows and at most two pending delegate messages."""

from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Sheet:
    row: int = 0        # zero is closed
    files: int = 3      # membership bits for A and B
    player: str = "-"   # none, playing, or waiting for the delegate
    pending: tuple = () # callbacks still associated with this player


def stopped(s):
    return replace(s, player="-", pending=(False,) * len(s.pending))


def button(s, keep_stop=True):
    if not s.row:
        return "closed"
    if s.row & s.files or keep_stop and s.player != "-":
        return "play" if s.player == "-" else "stop"
    return "removed"


def steps(s, *, keep_stop=True, ignore_identity=False, skip_close=False):
    for row, name in [(1, "A"), (2, "B")]:
        if s.row != row:
            yield name, replace(stopped(s), row=row)
    if s.pending:
        target = replace(s, pending=s.pending[1:])
        yield "D", stopped(target) if s.pending[0] or ignore_identity else target
    if not s.row:
        return
    yield "C", replace(s if skip_close else stopped(s), row=0)
    yield "U", s  # edit or retry changing fields but not the row ID
    if s.files & s.row:
        yield "W", replace(s, files=s.files ^ s.row)
    if button(s, keep_stop) == "play":
        yield "P", replace(s, player="playing")
        yield "R", s  # playback refused
        yield "E", s  # opening failed
    if button(s, keep_stop) == "stop":
        yield "S", stopped(s)
    if s.player == "playing" and len(s.pending) < 2:
        for cause in "FXN":  # finish, decode failure, unsuccessful finish
            yield cause, replace(s, player="pending", pending=s.pending + (True,))


def explore(*, keep_stop=True, **mutations):
    paths = {Sheet(): ""}
    queue = deque(paths)
    cases, bad = [], {}
    while queue:
        state = queue.popleft()
        for event, after in steps(state, keep_stop=keep_stop, **mutations):
            trace = paths[state] + event
            label = button(after, keep_stop)
            if after.player == "playing" and label == "removed":
                bad.setdefault("retention removes Stop", trace)
            if not after.row and after.player != "-":
                bad.setdefault("closed while active", trace)
            if event == "D" and not state.pending[0] and state.player != after.player:
                bad.setdefault("old callback changed the new player", trace)
            cases.append((trace, after.row, after.files, after.player, len(after.pending), label))
            if after not in paths:
                paths[after] = trace
                queue.append(after)
    return paths, cases, bad


if __name__ == "__main__":
    paths, cases, errors = explore()
    print(f"Playback model: {len(paths)} states, {len(cases)} edges")
    if "retention removes Stop" not in explore(keep_stop=False)[2]:
        raise AssertionError("missed removal of Stop during retention")
    for option, name in (("ignore_identity", "old callback changed the new player"),
                         ("skip_close", "closed while active")):
        if name not in explore(**{option: True})[2]:
            raise AssertionError(f"missed playback fault {option}")
        print(f"PASS playback control: {name}")
    for error, path in errors.items():
        print(f"FAIL playback {error}: {path}")
    raise SystemExit(int(bool(errors)))
