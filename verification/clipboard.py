"""Finite clipboard ownership model and transition-cover traces for both cores.

Uppercase A and B are transient writes. Lowercase a is the user's independent
copy of exactly the text A, without the marker. A dash denotes an empty board.
Only equality with the current write matters for the sequence number, assuming
no wrap. All automatic pastes in this relation post successfully.
"""

from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Board:
    value: str = "X"
    saved: str = ""
    owns: bool = False


def step(board, action, mac, *, carry=True, check_owner=True, keep_on_refusal=True):
    if action in ("X", "Y", "a", "-"):
        # A foreign write changes the revision, leaving a stale timer.
        return Board(action, board.saved, False)
    if action == "K":
        return Board("K")  # explicit clipboard fallback has no restore timer
    if action == "R":
        if board.saved and (board.owns or not check_owner):
            return Board(board.saved)
        return Board(board.value)
    if action in ("F", "G"):
        # Windows keeps the timer on refused paste (F) or copy-only (G).
        return board if board.owns and keep_on_refusal else Board(board.value)
    if action in ("A", "B"):
        if board.owns and carry:
            saved = board.saved
        elif board.value in ("A", "B") or (mac and board.value == "K"):
            saved = "-"
        else:
            saved = board.value
        return Board(action, saved, True)
    raise ValueError(action)


def serial(mac, **guards):
    """One shortest path to each source state plus each possible next action.

    The independent observer only remembers the last durable copy. It has no
    knowledge of pending snapshots, sequence numbers or timers.
    """
    actions = "ABXYa-KR" + ("" if mac else "FG")
    start = Board(), "X"
    paths = {start: ("", "")}
    queue = deque([start])
    cases = []
    while queue:
        source = queue.popleft()
        board, expected = source
        prefix, visible = paths[source]
        for action in actions:
            target = step(board, action, mac, **guards)
            wanted = expected
            if action in "XYa-K":
                wanted = action
            elif mac and action in "AB" and expected == "K":
                # Mac copyOnly marks the payload transient. A later automatic
                # paste deliberately filters it out of the snapshot.
                wanted = "-"
            trace = prefix + action
            after_restore = step(target, "R", mac, **guards)
            if after_restore != Board(wanted):
                raise ValueError(f"{trace}R restored {after_restore.value}, expected {wanted}")
            output = visible + target.value
            cases.append((trace + "R", output + wanted))
            key = target, wanted
            if key not in paths:
                queue.append(key)
                paths[key] = trace, output
    return len(paths), cases


def posting():
    """Two Mac posts can suspend independently after writing. A completion
    (1 or 2) must not change the clipboard. Force one last restore to expose
    any lost snapshot, including when a later post finished first.
    """
    for base in ("A1B2", "AB12", "AB21"):
        orders = [base] + [base[:i] + event + base[i:] for event in "YKR" for i in range(5)]
        for order in orders:
            board = Board()
            visible = ""
            for action in order + "R":
                if action not in "12":
                    board = step(board, action, True)
                visible += board.value
            yield order + "R", visible


def traces():
    # The runner passes these synthetic tokens directly to both test hosts.
    for platform in ("mac", "win"):
        _, cases = serial(platform == "mac")
        for actions, expected in cases:
            yield f"{platform} {actions} {expected}"
    for actions, expected in posting():
        yield f"post {actions} {expected}"


@dataclass(frozen=True)
class Paste:
    pc: str = "snapshot"
    board: str = "original"
    saved: str = ""
    ours: bool = False
    copied: bool = False
    at_key: str = ""


def copy_steps(p):
    """Insert a single external copy between paste operations. Intervals
    correspond to separate calls in PasteInserter and ClipboardPaster.
    """
    if not p.copied:
        yield "user copy", replace(p, board="new", copied=True, ours=False)
    if p.pc == "snapshot":
        yield "snapshot", replace(p, pc="write", saved=p.board)
        # Windows samples the revision before waiting for OpenClipboard.
        # A copy before that sample is outside this delivery attempt.
        if not p.copied:
            yield "first open busy", replace(p, pc="opening")
    elif p.pc == "opening":
        if p.board != "original":
            yield "changed before open", replace(p, pc="done")
        else:
            yield "snapshot on retry", replace(p, pc="write", saved=p.board)
            yield "copy-only snapshot on retry", replace(p, pc="copy", saved=p.board)
    elif p.pc in ("write", "copy"):
        if p.saved != p.board:
            yield "snapshot changed", replace(p, pc="done")
        elif p.pc == "copy":
            yield "copy only", replace(p, pc="done", board="permanent")
        else:
            yield "write transcript", replace(p, pc="sample", board="transcript")
    elif p.pc == "sample":
        yield "sample revision", replace(p, pc="key", ours=p.board == "transcript")
    elif p.pc == "key":
        # Like the final restore check below, the marker/revision guard and
        # key post are one model step. External OS races within it remain open.
        if p.ours and p.board == "transcript":
            yield "press paste", replace(p, pc="restore", at_key=p.board)
            # Windows can type after a refused press, then try to keep the
            # transcript if typing also fails. The timer may have run by then.
            # A permanent copy intentionally replaces the initial contents.
            # For this branch observe copies competing after the snapshot.
            if p.saved == "original":
                yield "press refused", replace(p, pc="fallback")
        else:
            yield "marker or revision changed", replace(p, pc="done")
    elif p.pc == "fallback":
        if p.ours:
            yield "restore before fallback", replace(p, board=p.saved, ours=False)
        yield "conditional copy", replace(p, pc="done", board="permanent" if p.ours else p.board)
    elif p.pc == "restore":
        # Windows rechecks both under OpenClipboard. Mac checks the marker
        # and rechecks the count before clearing. This model does not split
        # the final check from the clear, or model promise timeouts.
        match = p.ours and p.board == "transcript"
        yield "restore", replace(p, pc="done", board=p.saved if match else p.board)


def races(explore, require, *, at_key):
    # Check independently so the first violation cannot hide the second.
    def successors(p):
        if at_key and p.at_key:
            require(p.at_key == "transcript", f"key sent for {p.at_key} copy")
        if not at_key and p.pc == "done" and p.copied:
            require(p.board == "new", f"new copy lost, left {p.board}")
        yield from copy_steps(p)

    reached, edges = explore(Paste(), successors)
    return f"{len(reached)} states, {edges} edges"


@dataclass(frozen=True)
class Restore:
    board: Board = Board("A", "X", True)
    stage: str = "timer"
    second: bool = False


def retry_steps(r):
    # Windows. A has posted, B has not started yet. No foreign copies.
    # B can take over before the timer, during the open retry, or after it.
    if not r.second and r.stage != "opening":
        yield "paste B", Restore(step(r.board, "B", False), "second timer", True)
    if r.stage == "timer":
        # Keep the original snapshot available to B until the open completes.
        yield "A timer fires", replace(r, stage="opening")
    elif r.stage == "opening":
        yield "restore A", replace(r, board=Board("X"), stage="idle")
        yield "first open busy", replace(r, stage="retry gap")
    elif r.stage == "retry gap":
        yield "restore A on retry", replace(r, board=Board("X"), stage="idle")
        yield "open retries exhausted", replace(r, stage="later retry")
    elif r.stage == "later retry":
        yield "delayed retry succeeds", replace(r, board=Board("X"), stage="idle")
        yield "still busy, keep snapshot", replace(r, stage="idle")
    elif r.stage == "second timer":
        yield "restore B", replace(r, board=step(r.board, "R", False), stage="idle")


def restore_race(explore, require):
    def successors(r):
        if r.second and r.stage == "idle":
            require(r.board.value == "X", "lost the original clipboard")
        yield from retry_steps(r)

    reached, edges = explore(Restore(), successors)
    return f"{len(reached)} states, {edges} edges"


if __name__ == "__main__":
    print("\n".join(traces()))
