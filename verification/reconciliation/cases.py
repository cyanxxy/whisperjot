"""Generate an independent oracle for one manual retry, sweep and reindex."""

from itertools import permutations, product


def expected(order, prior, reply, days):
    # The recording is two days old. A one-day sweep can remove a partial.
    # Never-keep waits for complete words. Forever does no deletion at all.
    audio, called, words, partial = True, False, prior, prior == "part"
    disposition = None
    for event in order:
        if event == "S":
            called = audio
            if not called:
                disposition = "gone"
        elif event == "R" and called:
            if reply == "timeout":
                disposition = "failed" if words == "none" else "kept"
            elif reply == "longer" and words == "old":
                disposition = "kept"
            else:
                words = reply
                partial = reply == "longer"
                disposition = "partial" if partial else "full"
                if days == -1 and not partial:
                    audio = False
        elif event == "W":
            if words != "none" and (days == 1 or (days == -1 and not partial)):
                audio = False
        # I rebuilds the index without changing persistent data.
    return prior, reply, days, order, int(called), int(audio), words, int(partial), disposition


def cases():
    for order in permutations("SRWI"):
        if order.index("S") > order.index("R"):
            continue
        for prior, reply, days in product(("none", "part", "old"), ("new", "longer", "timeout"), (-1, 0, 1)):
            yield expected("".join(order), prior, reply, days)


if __name__ == "__main__":
    for row in cases():
        print(*row)
