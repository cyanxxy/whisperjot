"""One session folder, two possible row identities and a queue snapshot.

An intact waiting recording has another provider. A missing document
can be salvaged as a manual-only failure with no provider. Each drain
queries the index once, then checks the folder once per returned ID.
"""

from collections import deque
from dataclasses import dataclass, replace
from itertools import permutations


@dataclass(frozen=True)
class Folder:
    meta: str = "waiting"
    index: tuple = (("old", "waiting"),)
    selected: tuple = ()
    calls: int = 0
    attempts: int = 0

    @property
    def identity(self):
        return "old" if self.meta == "waiting" else "replacement"

    def save(self, status, unique):
        rows = {} if unique else dict(self.index)
        key = self.index[0][0] if unique and self.index else self.identity
        rows[key] = status
        return replace(self, meta=status, index=tuple(sorted(rows.items())))


def steps(s, *, unique, revalidate, queue_manual=False):
    if s.meta == "waiting":
        yield "metadata lost", replace(s, meta="missing")
    if s.meta == "missing":
        yield "reindex and salvage", s.save("manual", unique)
    elif s.meta != "deleted":
        yield "reindex", s.save(s.meta, unique)
    elif s.index:
        yield "prune missing folder", replace(s, index=())
    if s.meta not in ("missing", "deleted"):
        for key, _ in s.index:
            rows = () if unique else tuple(row for row in s.index if row[0] != key)
            yield "delete " + key, replace(s, meta="deleted", index=rows)
    if not s.selected:
        eligible = {"waiting", "timeout"}
        if queue_manual:
            eligible.add("manual")
        candidates = tuple(key for key, status in s.index if status in eligible)
        if candidates:
            # The original and reconstructed row can tie to the second.
            # The query has no secondary sort for equal start times.
            for order in permutations(candidates):
                yield "snapshot " + "+".join(order), replace(s, selected=order, calls=0)
        return
    key, *rest = s.selected
    after = replace(s, selected=tuple(rest))
    # A missing document can't be read. An intact one belongs to a
    # different provider. A successful answer is skipped by both queues.
    if s.meta in ("waiting", "missing", "deleted", "success") or (
            revalidate and (key != (s.index[0][0] if unique else s.identity) or s.meta not in eligible_after_read(queue_manual))):
        yield "skip " + key, after
        return
    sent = replace(after, calls=s.calls + 1)
    yield key + " answered", sent.save("success", unique)
    # Six is the equivalence class for all attempts over five. Neither
    # the exhausted status nor eligibility changes with further failures.
    attempts = min(6, s.attempts + 1)
    failed = replace(sent, attempts=attempts)
    yield key + " timeout", failed.save("exhausted" if attempts >= 5 else "timeout", unique)


def eligible_after_read(queue_manual):
    return {"timeout", "manual"} if queue_manual else {"timeout"}


def explore(unique=False, revalidate=False, queue_manual=False):
    initial = Folder()
    paths = {initial: ()}
    pending = deque([initial])
    violations = {}
    edges = 0
    while pending:
        state = pending.popleft()
        for event, after in steps(state, unique=unique, revalidate=revalidate, queue_manual=queue_manual):
            edges += 1
            path = paths[state] + (event,)
            if after not in paths:
                paths[after] = path
                pending.append(after)
            if len(after.index) > 1:
                violations.setdefault("two IDs", path)
            if after.meta == "deleted" and after.index:
                violations.setdefault("row survives deletion", path)
            if after.calls > state.calls and state.meta == "manual":
                violations.setdefault("manual-only audio selected", path)
            if after.calls > 1:
                violations.setdefault("two calls in one drain", path)
            if after.attempts > 5:
                violations.setdefault("exceeded retry budget", path)
    return len(paths), edges, violations


def main():
    count, edges, violations = explore(unique=True, revalidate=True)
    print(f"Reconciliation reference model: {count} states, {edges} edges. See native ReconciliationVerificationTests for implementation checks.")
    for rule, trace in violations.items():
        print(f"FAIL reconciliation {rule}: " + " -> ".join(trace))
    if "exceeded retry budget" not in explore()[2]:
        raise AssertionError("missed repeated attempts from stale rows")
    if "manual-only audio selected" not in explore(unique=True)[2]:
        raise AssertionError("missed candidate selected before reindex")
    if "manual-only audio selected" not in explore(unique=True, revalidate=True, queue_manual=True)[2]:
        raise AssertionError("missed accidental automatic eligibility")
    if set(explore(revalidate=True)[2]) != {"two IDs", "row survives deletion"}:
        raise AssertionError("revalidation must protect dispatch independently of list repair")
    print("PASS reconciliation controls: folder replacement and queued identity have separate effects")
    return int(bool(violations))


if __name__ == "__main__":
    raise SystemExit(main())
