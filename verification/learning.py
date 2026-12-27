"""Finite models for edit evidence and Undo. See README for the abstraction."""

from collections import deque
from dataclasses import dataclass, replace
from itertools import product
import sys


@dataclass(frozen=True)
class Evidence:
    # Ages saturate strictly past the expiry boundary. -1 denotes no evidence.
    ages: tuple = (-1, -1)
    declined: bool = False


def record(state, event, *, expire_on_boundary=False, forget_pending=True):
    """Two spelling keys with the same declined term but different right casing."""
    if event == "D":
        return Evidence(declined=True) if forget_pending else replace(state, declined=True)
    if event == "A":
        return replace(state, declined=False)
    if event == "R":
        return Evidence()
    if event in "NO":
        days = 30 if event == "N" else 31
        return replace(state, ages=tuple(min(age + days, 31) if age >= 0 else -1 for age in state.ages))
    if state.declined:
        return state
    ages = list(state.ages)
    if event != "E":
        for i, age in enumerate(ages):
            if age > 30 or (age == 30 and expire_on_boundary):
                ages[i] = -1
    if event != "C":
        index = int(event == "Y")
        if event == "E" or ages[index] >= 0:
            ages[index] = -1
        else:
            ages[index] = 0
    return Evidence(tuple(ages))


def evidence(**mutations):
    """Visit every edge from a shortest prefix and emit the reference observations.

    The low two bits represent pending spellings. Bit 2 represents refusal
    and bit 3 represents a correction returned on this step.
    """
    paths = {Evidence(): ("", "")}
    queue = deque(paths)
    cases = []
    while queue:
        state = queue.popleft()
        prefix, output = paths[state]
        for event in "XxYCEDARNO":
            target = record(state, event, **mutations)
            trace = prefix + event
            if target.declined and target.ages != (-1, -1):
                raise ValueError(f"{trace} left pending evidence after decline")
            index = int(event == "Y")
            eligible = not state.declined and event in "XxYCE"
            learned = eligible and (event in "CE" or 0 <= state.ages[index] <= 30)
            if eligible and event in "XxY" and learned != (target.ages[index] == -1):
                raise ValueError(f"{trace} used the wrong spelling threshold")
            if event in "XxYCE" and 31 in target.ages and event != "E":
                raise ValueError(f"{trace} retained expired evidence")
            mask = sum(1 << i for i, age in enumerate(target.ages) if age >= 0)
            code = format(mask + 4 * target.declined + 8 * learned, "X")
            path = trace, output + code
            cases.append(path)
            if target not in paths:
                queue.append(target)
                paths[target] = path
    return len(paths), cases


@dataclass(frozen=True)
class Entry:
    # Existing manual entry with casing off and an empty "heard as" field.
    spelling: str = ""
    casing: bool = False
    notice: frozenset = frozenset()
    chosen_spelling: bool = False
    chosen_case: bool = False
    undone: bool = False


def edits(entry):
    if entry.undone:
        return
    if not entry.spelling:
        yield "learn spelling", replace(entry, spelling="learned", notice=entry.notice | {"spelling"})
    if not entry.casing and not entry.chosen_case:
        yield "learn casing", replace(entry, casing=True, notice=entry.notice | {"casing"})
    if entry.spelling == "learned":
        yield "replace spelling manually", replace(entry, spelling="manual", chosen_spelling=True)
    if entry.casing and not entry.chosen_case:
        # Keep the notice open through both toggles. The second explicitly
        # selects the same value the learner had set.
        yield "choose casing off then on", replace(entry, chosen_case=True)
    if entry.notice:
        # A manual edit invalidates the learned entry snapshot.
        if entry.chosen_spelling or entry.chosen_case:
            yield "keep later edits", replace(entry, notice=frozenset(), undone=True)
            return
        yield "Undo", replace(entry, notice=frozenset(), undone=True,
                              spelling="" if "spelling" in entry.notice else entry.spelling,
                              casing=False if "casing" in entry.notice else entry.casing)


def undo(explore, require, field):
    def successors(entry):
        if field == "spelling" and entry.chosen_spelling:
            require(entry.spelling == "manual", "erased the later manual spelling")
        if field == "casing" and entry.chosen_case:
            require(entry.casing, "overrode the later casing choice")
        yield from edits(entry)

    states, edges = explore(Entry(), successors)
    return f"{len(states)} states, {edges} edges"


def notices():
    # A digit encodes 4 * entry ID + operation. Zero adds a new entry.
    # Otherwise bit 0 changes casing and bit 1 adds a spelling.
    yield ()
    for digit in range(8):
        yield (digit,)
        for other in range(4):
            yield digit, other + (4 if digit < 4 else 0)


def merge(*batches, preserve_add=True):
    fields = {}
    for batch in batches:
        for digit in batch:
            identity, action = divmod(digit, 4)
            prior = fields.get(identity, action)
            # Undo must remove an entry created anywhere in the group.
            if preserve_add and (prior == 0 or action == 0):
                fields[identity] = 0
            else:
                fields[identity] = prior | action
    return tuple(identity * 4 + flags for identity, flags in fields.items())


def notice_laws(require, *, preserve_add=True):
    domain = set(notices())
    require(len(domain) == 41, "incomplete notice domain")
    table = {(a, b): merge(a, b, preserve_add=preserve_add) for a, b in product(domain, repeat=2)}
    for (a, b), combined in table.items():
        require(combined in domain, "notice merge escaped the domain")
        history = a + b
        order = tuple(dict.fromkeys(d // 4 for d in history))
        require(tuple(d // 4 for d in combined) == order, f"changed notice order for {history}")
        for digit in combined:
            identity, action = divmod(digit, 4)
            changes = [d % 4 for d in history if d // 4 == identity]
            if 0 in changes:
                require(action == 0, f"lost addition in {a} + {b}")
            else:
                for bit in (1, 2):
                    require(bool(action & bit) == any(c & bit for c in changes), f"wrong undo field for {history}")
        for c in domain:
            require(table[combined, c] == table[a, table[b, c]], f"grouping changed Undo for {a}, {b}, {c}")
    return f"{len(domain)} notices, {len(table)} merges, {len(domain) ** 3} groupings"


def token(batch):
    return "".join(map(str, batch)) or "-"


if __name__ == "__main__":
    if sys.argv[1:] == ["notices"]:
        for a, b in product(notices(), repeat=2):
            print(token(a), token(b), token(merge(a, b)))
    else:
        for actions, expected in evidence()[1]:
            print(actions, expected)
