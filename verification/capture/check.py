"""Finite check of the write queue, gap markers and post-insertion warning.

One unit represents a packet of voiced input. In the Windows replay the
capture thread may reopen once between packets, independently of the writer.
The Mac replay injects conversion failures after metering. Every run includes
a successful suffix unless Windows has stopped after three write failures.
"""

from collections import deque
from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Queue:
    received: int = 0
    processed: int = 0
    disk: tuple = ()
    sink: tuple = ()
    gaps: tuple = ()
    reopened: int = -1
    pending_marker: bool = False
    opening_loss: bool = False
    failures: int = 0
    sending: bool = False


def steps(q, windows, mutation, count):
    if q.received < count:
        yield "receive", replace(q, received=q.received + 1)
        if windows and q.reopened == -1:
            if mutation == "sample writer":
                yield "reopen", replace(q, reopened=q.received, gaps=q.gaps + (len(q.disk),))
            else:
                yield "reopen", replace(q, reopened=q.received, pending_marker=True)
    if q.sending:
        yield "forward", replace(q, sending=False, sink=q.sink + (q.processed - 1,))
    elif q.pending_marker and q.processed == q.reopened:
        yield "mark", replace(q, pending_marker=False, gaps=q.gaps + (len(q.disk),))
    elif q.processed < q.received:
        next_packet = q.processed + 1
        if q.failures == 3:
            yield "skip", replace(q, processed=next_packet)
            return
        yield "write", replace(q, processed=next_packet, disk=q.disk + (q.processed,),
                               failures=q.failures if mutation == "no reset" else 0, sending=True)
        if next_packet < count:  # last packet is the good suffix
            yield "refuse", replace(q, processed=next_packet, gaps=q.gaps + (len(q.disk),),
                                    opening_loss=q.opening_loss or not q.disk,
                                    failures=q.failures + 1 if windows else 0,
                                    sink=q.sink + (q.processed,) if mutation == "send refused" else q.sink)


def explore(windows, mutation=None, count=7):
    traces = {Queue(): ()}
    pending = deque(traces)
    violations = {}
    edges = terminals = 0
    while pending:
        q = pending.popleft()
        path = traces[q]
        # Independent oracle from the ordered identities on disk. A started
        # packet can be on disk but still waiting for its own sink callback.
        if q.sink != (q.disk[:-1] if q.sending else q.disk):
            violations.setdefault("forwarded before write", path)
        if windows and q.failures == 3 and any(i in q.disk for i in range(q.processed - 3, q.processed)):
            violations.setdefault("stopped without three consecutive failures", path)
        if q.processed == count and not q.sending:
            terminals += 1
            if q.sink != q.disk or sorted(set(q.disk)) != list(q.disk):
                violations.setdefault("ordered drain", path)
            # Only packets saved from the old stream contribute to its duration.
            if q.reopened >= 0 and sum(i < q.reopened for i in q.disk) not in q.gaps:
                violations.setdefault("restart offset", path)
            if q.reopened >= 0 and len(q.disk) == count and q.gaps != (q.reopened,):
                violations.setdefault("extra restart marker", path)
            if not q.disk:
                continue  # no insertion
            lost = len(q.disk) < count or q.reopened > 0
            for partial in (False, True):
                opening = mutation != "forget opening" and q.opening_loss
                missing = ((partial and mutation != "forget partial") or opening
                           or q.failures == 3 or any(t > 0 for t in q.gaps))
                if partial and not missing:
                    violations.setdefault("model warning", path)
                elif not lost and not partial and missing:
                    violations.setdefault("false warning", path)
                elif lost and not missing:
                    reason = "leading loss" if len(q.disk) < count else "unreported restart"
                    violations.setdefault(reason, path)
                    if partial or q.failures == 3 or not q.gaps or max(q.gaps) > 0:
                        violations.setdefault("unclassified loss", path)
        for action, target in steps(q, windows, mutation, count):
            edges += 1
            if target not in traces:
                traces[target] = path + (action,)
                pending.append(target)
    return (len(traces), edges, terminals), violations


def main():
    failed = False
    for windows, platform in [(False, "Mac"), (True, "Windows")]:
        counts, findings = explore(windows)
        print(f"{platform} capture: {counts[0]} states, {counts[1]} edges, {counts[2]} terminal states")
        for issue, trace in findings.items():
            print(f"FAIL {platform} {issue}: {' → '.join(trace)}")
            failed = True
        controls = {"send refused": "forwarded before write", "forget partial": "model warning"}
        controls["forget opening"] = "leading loss"
        if windows:
            controls["no reset"] = "stopped without three consecutive failures"
            controls["sample writer"] = "restart offset"
        for mutation, expected in controls.items():
            if expected in findings or expected not in explore(windows, mutation)[1]:
                raise RuntimeError(f"ineffective control: {mutation}")
            print(f"PASS {platform} capture control: {mutation}")
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
