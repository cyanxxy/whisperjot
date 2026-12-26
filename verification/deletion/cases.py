"""Linear extensions of one retry and zero, one or two accepted edits."""

from itertools import permutations, product


def run(events, reply, versioned):
    raw = cleaned = "old"
    version = 0
    replaced = False
    for event in events:
        if event == "S":
            snapshot = version if versioned else cleaned
        elif event == "R":
            current = version if versioned else cleaned
            if reply == "full" and current == snapshot:
                raw, cleaned = "decoded", "replacement"
                replaced = True
        else:
            cleaned = {"A": "fix", "B": "old"}[event]
            version += 1
    return raw, cleaned, replaced


def schedules():
    for edits in ("", "A", "AB"):
        for order in permutations("SR" + edits):
            events = "".join(order)
            if events.index("R") < events.index("S") or ("B" in edits and events.index("A") > events.index("B")):
                continue
            for reply, days in product(("full", "partial", "offline"), (0, -1)):
                raw, clean, replaced = run(events, reply, True)
                agreement = run(events, reply, False) == (raw, clean, replaced)
                keep = days == 0 or not replaced
                yield events, reply, days, raw, clean, int(keep), int(agreement)


if __name__ == "__main__":
    rows = list(schedules())
    witnesses = [row for row in rows if not row[-1]]
    if len(rows) != 60 or len(witnesses) != 2 or any(row[:2] != ("SABR", "full") for row in witnesses):
        raise RuntimeError("Review retry and edit orders")
    for row in rows:
        print(*row)
