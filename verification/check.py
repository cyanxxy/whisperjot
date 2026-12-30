"""Explicit-state checks over the relations executed by both native suites."""

import json
from collections import deque
from graphlib import TopologicalSorter
from itertools import product
from pathlib import Path

import clipboard
import hotkeys
import learning
import live
import settings
from handoff import Handoff, moves
from reconnect import Queue, steps

VECTORS = Path(__file__).resolve().parents[1] / "shared/vectors"


def load(name):
    return json.loads((VECTORS / f"{name}.json").read_text(encoding="utf-8"))


class Violation(Exception):
    pass


def require(condition, reason):
    # Must also run under python -O.
    if not condition:
        raise Violation(reason)


def explore(start, successors):
    """Breadth first to a fixed point. Keep the shortest witness to each state."""
    pending = deque([start])
    paths = {start: ()}
    edges = 0
    while pending:
        state = pending.popleft()
        try:
            for action, target in successors(state):
                edges += 1
                if target not in paths:
                    paths[target] = paths[state] + (action,)
                    pending.append(target)
        except Violation as error:
            raise Violation(" → ".join((*paths[state], str(error)))) from error
    return paths.keys(), edges


def sessions(table):
    # A strictly increasing rank rules out nonterminal cycles of accepted
    # events. Ignored events can repeat forever, so this assumes no fairness.
    rank = {name: i for i, name in enumerate(
        ("idle", "warming", "recording", "recording:locked", "finalizing", "transcribing", "inserting")
    )}
    outcomes = {
        "inserted": "done:inserted",
        "frontmostChangedAwaitingChip": "done:awaitingChip",
        "insertionBlockedSecure": "done:heldForSecureField",
        "insertionFellBackToClipboard": "done:copiedToClipboard",
    }
    states, events = set(table["states"]), set(table["events"])
    require(len(states) == len(table["states"]) == 28 and len(events) == len(table["events"]) == 43,
            "review the state/event domains")
    steps = {}
    for edge in table["transitions"]:
        src, event, dst = edge["from"], edge["on"], edge["to"]
        require(src in states and dst in states and event in events, f"unknown edge {edge}")
        require((src, event) not in steps, f"nondeterministic edge {edge}")
        steps[src, event] = dst

    def successors(state):
        rest = state == "idle" or state not in rank
        for event in sorted(events):
            target = steps.get((state, event))
            trace = f"{state} + {event} → {target or 'ignored'}"
            if rest or event == "hotkeyBegin":
                require(target == ("warming" if rest and event == "hotkeyBegin" else None), trace)
            elif target is not None:
                require(rank.get(target, 7) > rank[state], f"cycle or regression: {trace}")
            if event == "cancel":
                require(target == (None if rest or state == "inserting" else "cancelled"), trace)
            if event == "finalize":
                require(target == ("finalizing" if state in ("warming", "recording", "recording:locked") else None), trace)
            if event.startswith("engineFailed:") and state.startswith("recording"):
                require(target == "finalizing", f"could discard captured audio: {trace}")
            if event == "noAudioCaptured":
                require(target == ("failed:noAudio" if state == "finalizing" else None), trace)
            if event == "queuedForRetry" or target == "done:queuedForRetry":
                require(target == ("done:queuedForRetry" if state == "transcribing" and event == "queuedForRetry" else None), trace)
            if event == "audioFinalized" or target == "transcribing":
                require(target == ("transcribing" if state == "finalizing" and event == "audioFinalized" else None), trace)
            if event == "transcriptReady" or target == "inserting":
                require(target == ("inserting" if state == "transcribing" and event == "transcriptReady" else None), trace)
            if state == "inserting" or event in outcomes or target in outcomes.values():
                require(target == (outcomes.get(event) if state == "inserting" else None), trace)
            if event.startswith("transcriptFailed:") and state == "transcribing":
                require(target == event.replace("transcriptFailed:", "failed:"), trace)
            yield event, target or state

    reached, edges = explore("idle", successors)
    require(reached == states, f"unreachable states: {states - reached}")
    require(all(any((s, e) in steps for e in events) for s in states), "dead end")
    return f"{len(reached)} reachable states, {edges} edges including ignored events"


def handoff(table, **guards):
    transitions = {(t["from"], t["on"]): t["to"] for t in table["transitions"]}
    graph = TopologicalSorter()
    leaves = set()

    def successors(q):
        if q is None:
            for released, keep in product((False, True), repeat=2):
                waiters = frozenset(["cancel", "finalize"] if released else ["cancel"])
                phase = "finalizing" if released else "recording"
                yield f"cancel A while {phase}, keep={keep}", Handoff(
                    state=transitions[phase, "cancel"], old_waiters=waiters, keep_old=keep)
            return
        if q.state != "cancelled" and not q.state.startswith("done:"):
            require(q.owner == "B", "old teardown detached active B")
        if q.quitting:
            require(q.state == "finalizing", "started transcription during shutdown")
        if q.duration_from or q.state in ("transcribing", "inserting") or q.state.startswith("done:"):
            require(q.duration_from == "B", "accepted A's stop result for B")
        if q.deleted:
            require(q.disk == "absent" and not q.words and not q.last_result, "resurrected deleted B")
        elif q.edited:
            require(q.words == "fix", "lost B's correction")
        if q.state.startswith("done:"):
            expected = q.state.split(":")[1]
            if expected == "heldForSecureField":
                expected = "heldSecure"
            require(q.disk == ("absent" if q.deleted else expected), "wrong History outcome")
            require(q.last_result == q.words and (q.deleted or q.words), "wrong paste-last buffer")

        options = list(moves(q, transitions, **guards))
        if not options:
            if q.quitting:
                require(q.disk == "recorded" and not q.words, "shutdown lost B")
            else:
                require(q.state.startswith("done:") and not q.owner, "B failed to finish")
            require(q.old_disk == ("cancelled" if q.keep_old else "deleted"), "A never settled")
            leaves.add((q.keep_old, q.edited, q.deleted, q.state))
        for event, target in options:
            graph.add(target, q)
            yield event, target

    reached, edges = explore(None, successors)
    graph.prepare()
    require(len(leaves) == 2 * (2 * 2 * 4 + 1), "incomplete handoff outcome coverage")
    return f"{len(reached)} states, {edges} edges, {len(leaves)} outcome classes"


def history(recovery, retention):
    triage = {(r["hasTranscript"], r["hasAudio"], r["isMostRecent"]): r["disposition"]
              for r in recovery["triage"]}
    require(len(triage) == len(recovery["triage"]) == 8, "incomplete recovery relation")
    for (text, audio, newest), result in triage.items():
        expected = ("surfaceStoredTranscript" if text else "failNoAudio" if not audio
                    else "autoTranscribe" if newest else "manualRetry")
        require(result == expected, f"recovery({text}, {audio}, {newest}) → {result}")
    # Composition: after a crash a transcript must still win when either
    # deletion path has already taken away the audio.
    rows = retention["cases"]
    shapes = {("inserted", True, False), ("inserted", True, True),
              ("recovered", True, False), ("recovered", True, True),
              ("silent", False, False), ("cancelled", False, False), ("failed", False, False)}
    domain = set(product((0, -1, 7), (10, 86460, 691200), shapes))
    for row in rows:
        days, age = row["audioRetentionDays"], row["ageSeconds"]
        status, text, partial = row["status"], row["hasTranscript"], row["isPartial"]
        key = days, age, (status, text, partial)
        require(key in domain, f"duplicate or unknown retention case {key}")
        domain.remove(key)
        eligible = text or status == "silent"
        immediate = eligible and days < 0 and not partial
        expired = eligible and days > 0 and age > days * 86400
        for path, expected in (("finishPurges", immediate), ("sweepPurges", immediate or expired)):
            removed = row[path]
            require(removed == expected, f"{key} → {path} = {removed}")
            for newest in (False, True):
                action = triage[text, not removed, newest]
                if text:
                    require(action == "surfaceStoredTranscript", f"lost stored words after {path}: {key}")
                elif status != "silent":
                    require(action != "failNoAudio", f"lost retry audio after {path}: {key}")
    require(not domain, f"unverified retention cases {domain}")
    return f"{len(triage)} recovery inputs, {len(rows) * 4} retention/recovery combinations"


def drains(table):
    # Membership is the pending signal. Check arbitrary interleavings of
    # coalescing arrivals and taking one signal, including arrivals mid-drain.
    order = ("launch", "networkRestored", "apiKeyChanged", "transcriptionConfigChanged")
    first = {}
    for row in table["drains"]:
        pending = frozenset(row["pending"])
        require(pending and pending not in first, f"invalid pending set {pending}")
        require(row["expect"] == [t for t in order if t in pending], f"lost or reordered trigger {row}")
        first[pending] = row["expect"][0]

    def successors(pending):
        for trigger in order:
            yield f"enqueue {trigger}", pending | {trigger}
        if pending:
            require(pending in first, f"no drain for {pending}")
            trigger = first[pending]
            require(trigger in pending, f"drain invented {trigger}")
            yield f"take {trigger}", pending - {trigger}

    reached, edges = explore(frozenset(), successors)
    require(len(reached) == 16 and len(first) == 15, "trigger domain changed")
    return f"{len(reached)} pending sets, {edges} edges"


def failures(mapping, retry, triggers):
    rules = {r["name"]: r for r in triggers["triggers"]}
    require(len(rules) == len(triggers["triggers"]) == 4 and set(rules) == set(triggers["order"]),
            "missing trigger rules")
    retryable = {"network", "timeout", "local_model", "rate_limit"}
    extra = {"launch": {"auth", "quota"}, "networkRestored": set(),
             "apiKeyChanged": {"auth", "quota", "model"}, "transcriptionConfigChanged": {"model"}}
    for trigger, codes in extra.items():
        rule = rules[trigger]
        require(set(rule["failedCodes"]) == retryable | codes, f"unexpected automatic retry set: {trigger}")
        require(rule["mayLiftQuota"] == ("quota" in codes), f"quota rule: {trigger}")
    kinds = {"offline": "offline", "network": "transient", "timeout": "transient",
             "accountAction": "accountWall", "retryManually": "permanent",
             "localModel": "transient", "auth": "accountWall", "rateLimitedDaily": "accountWall",
             "rateLimitedTransient": "throttled", "modelUnavailable": "configWall",
             "badRequest": "permanent", "emptyTranscript": "permanent", "safetyBlocked": "permanent",
             "noSpeech": "permanent", "audioUnreadable": "permanent", "unexpected": "permanent"}
    seen = set()
    for row in retry["cases"]:
        kind, online = row["error"]["kind"], row["online"]
        expected = "offline" if not online and kind in ("network", "timeout") else kinds[kind]
        require(row["expect"]["disposition"] == expected, f"wrong retry disposition {row}")
        seen.add((kind, online))
    require(seen == set(product(kinds, (True, False))), "missing retry error class")
    mapped = set()
    for row in mapping["cases"]:
        kind, state = row["error"]["kind"], row["state"]
        mapped.add(kind)
        expected = {"offline": "done:queuedForRetry", "noSpeech": "done:silent"}.get(kind)
        require(state == expected if expected else state.startswith("failed:"), f"nonterminal failure {row}")
        if kinds[kind] == "permanent":
            require(all(row.get("errorCode") not in rule["failedCodes"] for rule in rules.values()),
                    f"permanent failure auto-retried {row}")
    require(mapped == kinds.keys() - {"audioUnreadable", "unexpected"}, "missing failure mapping")
    return f"{len(seen)} error/connectivity pairs, {len(mapped)} service failure classes"


def reconnect(*, catch_up=True, recheck=True):
    graph = TopologicalSorter()
    terminals = set()

    def successors(q):
        require(q.requests <= 1, "duplicate automatic request")
        moves = list(steps(q, catch_up=catch_up, recheck=recheck))
        if not moves:
            require(q.row == "recovered" and q.requests == 1, f"stranded recording: {q}")
            terminals.add(q)
        for action, target in moves:
            graph.add(target, q)
            yield action, target

    reached, edges = explore(Queue(), successors)
    # A finite acyclic graph with only successful leaves gives termination
    # under this environment without needing a fairness assumption.
    graph.prepare()
    require(len(terminals) == 1, "unexpected final queue states")
    return f"{len(reached)} queue states, {edges} edges, one successful terminal"


def live_sender():
    return live.sender(explore, require)


def live_receiver():
    return live.receiver(explore, require)


def live_promotion():
    return live.promotion(require)


def clipboard_ownership():
    counts = []
    for mac in (True, False):
        try:
            states, cases = clipboard.serial(mac)
        except ValueError as error:
            raise Violation(str(error)) from error
        counts.append(f"{'Mac' if mac else 'Windows'} {states} states, {len(cases)} edges")
    orders = dict(clipboard.posting())
    require(len(orders) == 48, "incomplete Mac posting schedules")
    counts.append(f"{len(orders)} post orders")
    return ", ".join(counts)


def clipboard_snapshot():
    return clipboard.races(explore, require, at_key=False)


def clipboard_keys():
    return clipboard.races(explore, require, at_key=True)


def clipboard_retry():
    return clipboard.restore_race(explore, require)


def evidence():
    try:
        states, cases = learning.evidence()
    except ValueError as error:
        raise Violation(str(error)) from error
    require((states, len(cases)) == (15, 150), "incomplete learning domain")
    return f"{states} age and refusal states, {len(cases)} edges"


def undo_spelling():
    return learning.undo(explore, require, "spelling")


def undo_casing():
    return learning.undo(explore, require, "casing")


def notice_laws():
    return learning.notice_laws(require)


def key_routing():
    return hotkeys.check(require)


def late_double_tap():
    return hotkeys.timer(explore, require)


def combo_repeat():
    return hotkeys.combo(explore, require)


def resync_repeat():
    return hotkeys.resync(require)


def settings_writers():
    return settings.verify(explore, require)


def main():
    checks = [
        (sessions, ["state-machine"]),
        (settings_writers, []),
        (key_routing, []),
        (late_double_tap, []),
        (combo_repeat, []),
        (resync_repeat, []),
        (handoff, ["state-machine"]),
        (live_sender, []),
        (live_receiver, []),
        (live_promotion, []),
        (history, ["recovery", "retention"]),
        (drains, ["drain-triggers"]),
        (reconnect, []),
        (failures, ["failure-mapping", "retry-disposition", "drain-triggers"]),
        (clipboard_ownership, []),
        (clipboard_snapshot, []),
        (clipboard_keys, []),
        (clipboard_retry, []),
        (evidence, []),
        (notice_laws, []),
        (undo_spelling, []),
        (undo_casing, []),
    ]
    failed = False
    for check, names in checks:
        try:
            print(f"PASS {check.__name__}: {check(*map(load, names))}")
        except Violation as error:
            print(f"FAIL {check.__name__}: {error}")
            failed = True
    raise SystemExit(int(failed))


if __name__ == "__main__":
    main()
