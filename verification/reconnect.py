"""One offline dictation races one reconnect and the exit of a previous drain.

Windows RetryQueue.RunPendingAsync, Post and DidPark. A semaphore owner is
unique. Unstarted workers and workers past Release are interchangeable within
each group. Only the owner can issue a request. See README for assumptions.
"""

from dataclasses import dataclass, replace


@dataclass(frozen=True)
class Queue:
    network: str = "offline"
    park: str = "writing"
    row: str = "absent"
    trigger: bool = False
    late: bool = False
    owner: str = "check"
    ready: int = 0
    released: int = 0
    checking_late: int = 0
    requests: int = 0


def steps(q, *, catch_up=True, recheck=True):
    # The request captured generation zero before it discovered the outage.
    # Post increments it before setting the pending bit. Enqueueing work can
    # be delayed until after another worker has already consumed that bit.
    if q.network == "offline":
        yield "increment generation", replace(q, network="posting")
    elif q.network == "posting":
        yield "post reconnect", replace(q, network="posted", trigger=True)
    elif q.network == "posted":
        yield "schedule reconnect", replace(q, network="done", ready=q.ready + 1)

    if q.park == "writing":
        yield "publish queued row", replace(q, park="compare", row="queued")
    elif q.park == "compare":
        missed = catch_up and q.network != "offline"
        yield "compare generation", replace(q, park="enqueue" if missed else "done")
    elif q.park == "enqueue":
        yield "enqueue late row", replace(q, late=True, park="posted")
    elif q.park == "posted":
        yield "schedule catch-up", replace(q, park="done", ready=q.ready + 1)

    if q.ready:
        if q.owner:
            yield "worker finds busy gate", replace(q, ready=q.ready - 1)
        else:
            yield "worker enters", replace(q, ready=q.ready - 1, owner="check")
    if q.released:
        # Either signal can require another pass. A positive read remains
        # sufficient even if another worker consumes the signal before Wait.
        yield "recheck trigger after release", replace(
            q, released=q.released - 1, ready=q.ready + int(recheck and q.trigger),
            checking_late=q.checking_late + int(recheck and not q.trigger))
    if q.checking_late:
        yield "recheck late arrivals", replace(
            q, checking_late=q.checking_late - 1, ready=q.ready + int(q.late))

    if q.owner == "check":
        yield "read trigger", replace(q, owner="takeLate" if q.trigger else "checkLate")
    elif q.owner == "checkLate":
        yield "read late arrivals", replace(q, owner="takeLate" if q.late else "release")
    elif q.owner == "takeLate":
        yield "take late arrivals", replace(q, late=False, owner="takeTrigger")
    elif q.owner == "takeTrigger":
        # One trigger bit and one row. A targeted and a full drain both
        # query the same row. This is the successful TakePending linearization.
        yield "take reconnect", replace(q, trigger=False, owner="query")
    elif q.owner == "query":
        yield "query History", replace(q, owner="send" if q.row == "queued" else "check")
    elif q.owner == "send":
        yield "send recording", replace(q, owner="finish", requests=q.requests + 1)
    elif q.owner == "finish":
        yield "save words", replace(q, owner="check", row="recovered")
    elif q.owner == "release":
        yield "release gate", replace(q, owner="", released=q.released + 1)
