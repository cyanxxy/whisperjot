"""An independent oracle for overlapping saves and for which changes fix a service."""

from itertools import permutations, product

OLD = 3


def orders(extra):
    for order in sorted(set(permutations(["start:0", "answer:0", "start:1", "answer:1", extra]))):
        if all(order.index(f"start:{i}") < order.index(f"answer:{i}") for i in (0, 1)):
            yield order


def save(shapes, events):
    """Shapes: 0 a new pair, 1 only the resource, 2 only the key."""
    resource, key, service = OLD, OLD, 0
    commits, outcomes, live = 0, ["none", "none"], {}
    for event in events:
        name, i = event.split(":")[0], int(event.split(":")[1])
        if name == "start":
            # A newer press overtakes the other window, whatever becomes of it.
            for other in live.values():
                other["stale"] = True
            if shapes[i] == 1 and key is None:
                outcomes[i] = "unreadable"
                continue
            live[i] = dict(resource=resource if shapes[i] == 2 else i, key=None if shapes[i] == 1 else i,
                           base=resource, stale=False)
        elif name in ("cancel", "edit"):
            if i in live:
                live[i]["stale"] = True
        elif name in ("service", "replace", "remove", "resource"):
            if name == "service":
                service = 1
            if name == "replace":
                key = 2
            if name == "remove":
                key = None
            if name == "resource":
                resource = 2
            for draft in live.values():
                draft["stale"] = True
        elif i in live:
            draft = live.pop(i)
            if draft["stale"]:
                outcomes[i] = "superseded"
            elif name == "reject":
                outcomes[i] = "rejected"
            elif name == "refuse" and draft["key"] is not None:
                outcomes[i] = "refused"
            else:
                outcomes[i] = "stored"
                commits += draft["key"] is not None or draft["resource"] != draft["base"]
                resource, key = draft["resource"], key if draft["key"] is None else draft["key"]
    return dict(shapes=list(shapes), events=list(events), pair=[resource, 4 if key is None else key],
                commits=commits, outcomes=outcomes)


def saves():
    extras = ["cancel:0", "cancel:1", "edit:0", "edit:1", "service:0", "replace:0", "remove:0", "resource:0"]
    replies = [("accept", "accept"), ("reject", "accept"), ("accept", "refuse"), ("offline", "offline")]
    shapes = list(product(range(3), repeat=2))
    count = 0
    for extra in extras:
        for order in orders(extra):
            for reply in replies:
                events = [f"{reply[int(e[-1])]}:{e[-1]}" if e.startswith("answer") else e for e in order]
                yield save(shapes[count % len(shapes)], events)
                count += 1


def correct(start, problem, steps):
    """Services 0 and 1, 2 for none. Ready 0 no, 1 yes, 2 not known yet."""
    last, owed, parked, drains = tuple(start), {}, {}, []
    for change, *now in steps:
        now = tuple(now)
        chosen = now[0]
        if chosen != last[0]:
            if last[0] != 2:
                parked[last[0]] = problem
            problem = parked.pop(chosen, 0)
            if chosen != 2:
                owed[chosen] = max(owed.get(chosen, 0), 0)
        if change in (0, 1):
            owed[change] = 2
        elif change in (2, 3):
            about = change - 2
            if not (about == chosen and now == last and now[2] == 1):
                owed[about] = max(owed.get(about, 0), 1)
        drain = 0
        if chosen != 2 and now[2] == 1 and chosen in owed:
            fix = owed.pop(chosen)
            if fix == 2 or (fix == 1 and problem == 2):
                problem = 0
            if not problem:
                drain = 2 if fix == 2 else 1
        drains.append(drain)
        last = now
    return dict(start=list(start), problem=0, steps=[list(s) for s in steps], drains=drains, held=problem)


def corrections():
    snapshots = [(s, c, r) for s, c, r in product((0, 1), (0, 1), (0, 1, 2))] + [(2, 0, 1)]
    changes = [(k, *now) for k in range(5) for now in snapshots]
    for start, step, problem in product(snapshots, changes, range(3)):
        yield {**correct(start, problem, [step]), "problem": problem}
    # Three steps reach every combination of owed fixes and parked errors.
    count = len(changes)
    for i in range(0, count ** 3, 131):
        steps = [changes[i % count], changes[i // count % count], changes[i // count ** 2]]
        start, problem = snapshots[i % len(snapshots)], i % 3
        yield {**correct(start, problem, steps), "problem": problem}


def replies():
    # Selected and answering services, old and incoming verdicts, matching
    # configuration and credential. The parked slot starts empty.
    for selected, target, old, reply, config, key in product(range(2), range(2), range(3), range(3), range(2), range(2)):
        current = reply if config and key and selected == target else old
        parked = reply if config and key and selected != target else 0
        yield [selected, target, old, reply, config, key, current, parked]
