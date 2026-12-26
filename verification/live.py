"""Finite models for the Mac live transcription pumps. See README for the cut
between the send loop and the independent response/finish race.
"""

from dataclasses import dataclass, replace
from graphlib import TopologicalSorter
from itertools import product


@dataclass(frozen=True)
class Sender:
    # Packet IDs preserve order, even when two chunks have the same size.
    disk: tuple = ()
    ring: tuple = ()
    commands: tuple = ()
    draining: tuple = ()
    delivered: tuple = ()
    dropped: tuple = ()
    producer: str = "write"
    socket: str = "setup"


def send_steps(s, *, jump_queue=False):
    # AudioCaptureEngine writes on one serial queue. Stop must join it
    # before the coordinator calls finish. An append and wake are separate.
    if s.producer == "write":
        if len(s.disk) < 3:
            yield "write PCM", replace(s, disk=s.disk + (len(s.disk),), producer="append")
        if s.disk:
            yield "stop returns", replace(s, producer="stopped")
    elif s.producer == "append":
        full = len(s.ring) == 2
        yield "append PCM", replace(s, ring=s.ring[-1:] + s.disk[-1:], producer="wake",
                                    dropped=s.dropped + (s.ring[:1] if full else ()))
    elif s.producer == "wake":
        yield "enqueue wake", replace(s, commands=s.commands + ("wake",), producer="write")
    elif s.producer == "stopped":
        if s.socket in ("setup", "failed"):
            yield "finish without sending end", replace(s, socket="closed", producer="finished")
        else:
            yield "enqueue end", replace(s, commands=s.commands + ("end",), producer="finished")
    if s.socket == "setup":
        yield "open pumps", replace(s, socket="ready")
    elif s.socket == "ready":
        if s.draining:
            yield "send returns", replace(s, delivered=s.delivered + s.draining[:1], draining=s.draining[1:])
            yield "send throws", replace(s, socket="failed")
        elif s.commands:
            command = s.commands[0]
            # With one producer, draining earlier wakes can collect chunks
            # whose own wake has not yet been enqueued.
            yield f"take {command}", replace(s, ring=(), draining=s.ring, commands=s.commands[1:],
                                            socket="end" if command == "end" else "ready")
        if jump_queue and "end" in s.commands:
            yield "end overtakes audio", replace(s, socket="end")


def sender(explore, require, **mutations):
    ends = set()
    graph = TopologicalSorter()

    def successors(s):
        require(not s.delivered or s.socket != "setup", "sent before setup")
        # A committed packet is in exactly one place, including the small
        # interval between write and append. Loss must be explicit eviction.
        unqueued = s.disk[-1:] if s.producer == "append" else ()
        accounted = s.delivered + s.draining + s.ring + unqueued + s.dropped
        require(tuple(sorted(accounted)) == s.disk, "duplicated, lost or uncommitted packet")
        require(len(s.ring) <= 2, "ring exceeded capacity")
        require(tuple(sorted(s.delivered)) == s.delivered, "wire order changed")
        if s.socket == "end":
            require(s.producer == "finished" and not s.ring and not s.draining, "end with queued audio")
            require(tuple(p for p in s.disk if p not in s.dropped) == s.delivered, "reordered or missing audio")
            ends.add((len(s.disk), bool(s.dropped)))
        options = list(send_steps(s, **mutations))
        if not options:
            require(s.socket in ("closed", "failed", "end") and s.producer == "finished", "wedged sender")
        for action, target in options:
            graph.add(target, s)
            yield action, target

    reached, edges = explore(Sender(), successors)
    graph.prepare()
    require(ends == {(1, False), (2, False), (3, False), (3, True)}, "missing end cases")
    return f"{len(reached)} sender states, {edges} edges"


@dataclass(frozen=True)
class Turn:
    end: str = "waiting"
    # Count the two authoritative updates independently of the visible preview.
    finals: int = 0
    preview: bool = False
    complete: bool = False
    failed: bool = False
    accepted: bool = False


def turn_steps(t, *, ordered=True, trust_preview=False, trust_early=False, skip_flush=False):
    if t.accepted or t.failed:
        return
    if t.end == "waiting":
        yield "start end send", replace(t, end="sending")
    elif t.end == "sending":
        yield "flush end", replace(t, end="flushed")
        yield "end send fails", replace(t, failed=True)
    if not t.complete:
        yield "preview", replace(t, preview=True)
        if t.finals < 2:
            yield f"final {t.finals + 1}", replace(t, finals=t.finals + 1, preview=False)
        if t.end == "waiting":
            yield "early completion", replace(t, complete=trust_early)
            yield "goAway before end", replace(t, failed=True)
        elif t.finals == 2 or not ordered or (trust_preview and t.preview):
            yield "completion", replace(t, complete=True)
        yield "receive fails", replace(t, failed=True)
    else:
        # A late disconnect is harmless. A late final is possible only
        # under the weaker ordering contract.
        if not ordered and t.finals < 2:
            yield "late final", replace(t, finals=t.finals + 1)
        if (t.finals or (trust_preview and t.preview)) and (t.end == "flushed" or skip_flush):
            yield "promote", replace(t, accepted=True)


def receiver(explore, require, **assumptions):
    def successors(t):
        if t.accepted:
            require(t.end == "flushed", "promotion before successful flush")
            require(t.finals == 2, "promotion before the last final")
        yield from turn_steps(t, **assumptions)

    reached, edges = explore(Turn(), successors)
    require(any(t.accepted for t in reached), "no successful turn")
    require(any(t.complete and t.end == "sending" for t in reached), "reply never raced the send")
    return f"{len(reached)} receiver states, {edges} edges"


def promotion(require, *, check_bytes=True, check_drop=True):
    # At finish's decision point the different ways of reaching these
    # observations are immaterial. Include inconsistent inputs to check
    # each independent guard, even when another layer normally rules them out.
    results = {"live": 0, "clear": 0, "fallback": 0, "cancel": 0}
    for bits, delta, text in product(product((False, True), repeat=7), (-1, 0, 1),
                                     ("absent", "words", "clear")):
        setup, flush, ended, failure, expired, dropped, cancelled = bits
        outcome = "fallback"
        if cancelled:
            outcome = "cancel"
        elif setup and flush and ended and not failure and not expired:
            if not (check_drop and dropped) and not (check_bytes and delta):
                outcome = {"words": "live", "clear": "clear", "absent": "fallback"}[text]
        results[outcome] += 1
        complete = bits == (True, True, True, False, False, False, False) and delta == 0
        if outcome in ("live", "clear"):
            require(complete and text != "absent", f"unsafe {outcome}: {bits}, bytes delta {delta}, {text}")
        if complete and text != "absent":
            require(outcome == ("live" if text == "words" else "clear"), f"lost final {text}")
    return f"{sum(results.values())} finish combinations, {results}"
