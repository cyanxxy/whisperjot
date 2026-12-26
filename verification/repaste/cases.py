"""Last-dictation expectations and a literal substring search corpus."""

from itertools import product
import sys


def cases():
    # The target is the latest completed dictation, never an older row.
    # A successful manual change updates that row. A failed retry leaves it.
    for route, partial in product(("direct", "copy", "changed", "held"), (0, 1)):
        for action, expected in (
            ("steady", "clean"), ("insideEdit", "fix"), ("insideDelete", "-"),
            ("insideClear", "clean"), ("clear", "-"), ("other", "clean"),
            ("cancel", "clean"), ("next", "new"), ("failed", "clean"),
            ("edit", "fix"), ("delete", "-"), ("retry", "retry"),
        ):
            yield f"{route} {partial} {action} {expected}"


def patterns():
    for length in range(1, 4):
        for sequence in product("x%_\\", repeat=length):
            yield "".join(sequence)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        print("\n".join(patterns()))
    else:
        print("\n".join(cases()))
