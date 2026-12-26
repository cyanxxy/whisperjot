"""Owner-thread abstraction of two DictationCoordinator sessions.

A was just cancelled with a stop in progress. Its stop has a cancellation
waiter and, if key-up preceded Esc, also a finalization waiter. B can begin
at any point. History actions are serialized within B's insertion interval.
"""

from dataclasses import dataclass, replace


OUTCOMES = {
    "inserted": "inserted",
    "frontmostChangedAwaitingChip": "awaitingChip",
    "insertionFellBackToClipboard": "copiedToClipboard",
    "insertionBlockedSecure": "heldSecure",
}


@dataclass(frozen=True)
class Handoff:
    state: str = "cancelled"
    owner: str = "A"
    old_waiters: frozenset = frozenset()
    old_stopped: bool = False
    old_disk: str = "cancel_pending"
    keep_old: bool = False
    disk: str = "absent"
    duration_from: str = ""
    words: str = ""
    edited: bool = False
    deleted: bool = False
    last_result: str = ""
    quitting: bool = False


def moves(q, transitions, *, guard_stop=True, guard_cleanup=True, read_latest=True, honor_delete=True,
          defer_upload=True):
    # The first branch represents the stop result becoming available. Each
    # waiter must still run on the owner, possibly after the next key-down.
    if not q.old_stopped:
        yield "A stop returns", replace(q, old_stopped=True)
    else:
        for waiter in sorted(q.old_waiters):
            pending = replace(q, old_waiters=q.old_waiters - {waiter})
            if waiter == "cancel":
                clear = q.owner == "A" or not guard_cleanup
                yield "A completeCancel", replace(
                    pending, owner="" if clear else q.owner,
                    old_disk="cancelled" if q.keep_old else "deleted")
            elif q.state == "finalizing" and q.owner and (q.owner == "A" or not guard_stop):
                yield "A completeFinalize", finish_stop(pending, "A", transitions, defer_upload)
            else:
                yield "drop stale A finalize", pending

    def advance(event, **effects):
        return replace(q, state=transitions[q.state, event], **effects)

    if q.state == "cancelled":
        yield "begin B", advance("hotkeyBegin", owner="B", disk="recording")
    elif q.state == "warming":
        yield "B engine starts", advance("engineStarted")
        yield "release B early", advance("finalize")
    elif q.state in ("recording", "recording:locked"):
        yield "quit during B", advance("finalize", quitting=True)
        if q.state == "recording":
            yield "lock B", advance("lockIn")
        yield "release B", advance("finalize")
    elif q.state == "finalizing":
        if not q.quitting:
            yield "quit while stopping B", replace(q, quitting=True)
        if q.disk != "recorded":
            yield "B completeFinalize", finish_stop(q, "B", transitions, defer_upload)
    elif q.state == "transcribing":
        # CompleteTranscription saves both words and status before suspending
        # on insertion. No observer re-entry inside this synchronous prefix.
        yield "B transcript", advance("transcriptReady", disk="transcribing", words="original")
    elif q.state == "inserting":
        if not q.deleted:
            if not q.edited:
                yield "correct B", replace(q, words="fix", edited=True)
            yield "delete B", replace(q, words="", deleted=True, disk="absent")
        for event, status in OUTCOMES.items():
            # The outcome uses the latest saved words. If the folder has
            # disappeared, the coordinator still reports the insertion result.
            gone = q.deleted and honor_delete
            words = "" if gone else q.words if read_latest and q.words else "original"
            yield event, advance(event, owner="", disk="absent" if gone else status,
                                 words=words, last_result=words)


def finish_stop(q, source, transitions, defer_upload):
    # Shutdown leaves the reducer in finalizing with a recorded file. The
    # application waits for stop tasks, not for a terminal reducer event.
    if q.quitting and defer_upload:
        return replace(q, disk="recorded", duration_from=source)
    return replace(q, state=transitions[q.state, "audioFinalized"], disk="recorded", duration_from=source)
