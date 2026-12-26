"""Generate an outcome oracle for the real LongClip implementations.

C completed, P partial, E empty on voiced input, F failure, X cancellation.
The split scripts first hear a partial on the whole clip. Their two child
decodes are below the split threshold. The parent wins a failed recovery.
"""

from itertools import product


def join(script):
    if "X" in script:
        return "cancel"
    words = [chr(97 + i) for i, status in enumerate(script) if status in "CP"]
    if not words and "F" in script:
        return "failure"
    kind = "complete" if all(status == "C" for status in script) else "partial"
    return kind + ":" + "_".join(words)


def cases():
    for pieces in product("CPEFX", repeat=3):
        yield "join", "".join(pieces), join(pieces)
    for first in ("z", "🎙", "abc", "longer"):
        for halves in product("CPEFX", repeat=2):
            recovered = join(halves)
            if recovered != "cancel":
                words = recovered.partition(":")[2]
                if len(words.encode("utf-16-le")) < len(first.encode("utf-16-le")):
                    recovered = "partial:" + first
            yield first, "".join(halves), recovered


if __name__ == "__main__":
    for case in cases():
        print(*case)
