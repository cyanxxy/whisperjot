"""One cancelled retry through the Swift race. Enumerate serial event orders."""

from collections import Counter
from itertools import permutations


def require(condition, detail):
    if not condition:
        raise AssertionError(detail)


def schedules():
    # The caller has already cancelled. EngineHTTP has started a fresh task and
    # a timer. The synchronous handler stops work and queues a latch resolution.
    # Split the worker's cancellation check from dispatch. This permits an
    # in-flight request whose completion is delivered after work.cancel().
    for order in permutations(("check", "start", "work", "timer", "handler", "abort", "wait", "return")):
        pos = order.index
        if not (pos("check") < pos("start") < pos("work")
                and pos("handler") < pos("abort")
                and pos("handler") < pos("wait") < pos("return")):
            continue
        if min(map(pos, ("work", "timer", "abort"))) < pos("return"):
            yield order


def run(order, policy):
    winner = observed = None
    dispatched = checked = False
    for event in order:
        if event == "check":
            checked = order.index("handler") > order.index(event)
        elif event == "start":
            dispatched = checked
        elif event in ("work", "timer", "abort"):
            value = "failed" if event == "work" and not dispatched else event
            if winner is None or policy == "replace":
                winner = value
        elif event == "return":
            observed = winner
    return dispatched, observed, winner


def main():
    outcomes = Counter()
    split = 0
    for order in schedules():
        sent, seen, stored = run(order, "first")
        require(seen is not None and seen == stored, order)
        require(seen != "work" or sent, order)
        if order.index("handler") < order.index("check"):
            require(not sent, order)
        outcomes[sent, seen] += 1
        _, original, last = run(order, "replace")
        split += original != last

    require(set(outcomes) == {(False, "failed"), (True, "work"),
                              (False, "timer"), (True, "timer"),
                              (False, "abort"), (True, "abort")}, outcomes)
    require(split > 0, "last-writer mutation survived")
    print(f"PASS deadline arbitration: {sum(outcomes.values())} orders, "
          f"{outcomes[True, 'abort']} with dispatch but caller abort, "
          f"{split} split answers under replacement")


if __name__ == "__main__":
    main()
