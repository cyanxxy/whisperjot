"""One to three corrections arriving at a nearly full learning store."""

from itertools import product
import json
import sys

MONTH = 30 * 86400 * 1000  # milliseconds


def ages(size, layout):
    if layout == "equal":
        return [0] * size
    if layout == "ascending":
        return list(range(1, size + 1))
    if layout == "descending":
        return list(range(size, 0, -1))
    if layout == "edge":
        return [MONTH + 1, MONTH, MONTH - 1] + [10] * (size - 3)
    if layout == "mixed":
        return ([MONTH + 1, 0, MONTH, MONTH - 1, 5] * 40)[:size]
    raise ValueError(layout)


def case(size, layout, actions):
    age = ages(size, layout)
    request = []
    fresh = size
    for action in actions:
        if action == "N":
            request.append(fresh)
            fresh += 1
        else:
            request.append(0 if action == "F" else size - 1)
    # Choose the latest 200 unexpired singletons only after accounting
    # for the entire observation. Tied oldest sightings leave in FIFO order.
    entries = [(i, age[i]) for i in range(size) if age[i] <= MONTH]
    retained = {i for i, _ in entries}
    accepted = [i for i in request if i in retained]
    # Even a previously known key is a fresh sighting after expiry.
    entries += [(i, 0) for i in request if i not in retained]
    singletons = [(i, prior) for i, prior in entries if i not in accepted]
    if len(singletons) > 200:
        singletons = sorted(singletons, key=lambda record: -record[1])[-200:]
    return dict(name=f"{size}/{layout}/{actions}", ages=age, request=request,
                learned=accepted, pending=[i for i, _ in singletons])


if __name__ == "__main__":
    rows = [case(*args) for args in product(
        (197, 198, 199, 200), ("equal", "ascending", "descending", "edge", "mixed"),
        ("N", "NN", "NNN", "FN", "NF", "NNF", "LNN", "FLN"))]
    print(f"Evidence: {len(rows)} batches, {sum(bool(r['learned']) for r in rows)} with repeats", file=sys.stderr)
    print(json.dumps(rows, separators=(",", ":")))
