"""Three sessions, one answer per reader, two cancellations and one upload."""

from itertools import permutations
import sys


def traces():
    # Project each schedule onto the fixed session lifecycle. An answer is
    # allowed anywhere after its read is initiated, even after cancellation.
    for events in permutations("A-B+C!abc"):
        if "".join(c for c in events if not c.islower()) != "A-B+C!":
            continue
        if all(events.index(x.upper()) < events.index(x) for x in "abc"):
            yield "".join(events)


def simulate(events, guarded=True):
    active = terms = captured = None
    for event in events:
        if event.isupper():
            active, terms = event.lower(), None
        elif event.islower():
            if active and (not guarded or event == active):
                terms = event
        elif event == "!":
            captured = terms
            active = None
        else:
            active = None
    return captured


if __name__ == "__main__":
    rows = list(traces())
    wrong = 0
    for events in rows:
        expected = "c" if events.index("c") < events.index("!") else None
        if simulate(events) != expected:
            raise RuntimeError(events)
        if simulate(events, guarded=False) != expected:
            wrong += 1
    if not wrong or not rows:
        raise RuntimeError("No stale-completion witness")
    print(f"Screen callbacks: {len(rows)} orders, removing session check breaks {wrong}", file=sys.stderr)
    print(" ".join(rows))
