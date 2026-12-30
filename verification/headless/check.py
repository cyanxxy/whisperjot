"""Finite models for command admission, startup cancellation and owner dispatch."""

from collections import deque
from itertools import permutations, product


def admission():
    """Expected admission for the extracted command in probe.py."""
    for service in ("Gemini", "OpenAI", "Meta", "Microsoft", "ElevenLabs", "Xai", "OpenRouter", "Parakeet", "Gguf"):
        bits = 2 if service in ("Gemini", "OpenAI") else 4 if service in ("Parakeet", "Gguf", "Microsoft") else 3
        for verbose in (False, True):
            for values in product((False, True), repeat=bits):
                gemini, openai = values[:2]
                ready = gemini if service == "Gemini" else openai if service == "OpenAI" else all(values[2:])
                mask = sum(bit << i for i, bit in enumerate(values))
                yield f"{service} {verbose} {mask} {ready}"


def schedules():
    # H includes the deferred microphone start. S is completion of startup
    # recovery. After both Q and S, let disposal run before any further keys.
    for order in permutations("HUQS"):
        if order.index("H") < order.index("U"):
            yield "".join(order)


def lifecycle(order, *, observe_immediately=True):
    stopping = started = began = sent = False
    for event in order:
        if event == "Q":
            stopping = True
        elif event == "S":
            started = True
        elif event == "H":
            began = True
        elif event == "U":
            sent = began
        if stopping and (started or observe_immediately):
            break
    return "inserted" if sent else "recorded" if began else "idle"


def dispatch(*, lifo=False, drain=True):
    # Four distinct cross-thread operations, one at a time per producer.
    # A Send's producer cannot advance before that callback has executed.
    # Closing forbids future enqueues. Accepted work drains on the owner.
    states = edges = finished = 0
    for modes in product("PS", repeat=4):
        initial = (False, (), (), (), ())
        seen = {initial}
        pending = deque([initial])
        while pending:
            closed, attempted, accepted, queue, ran = pending.popleft()
            states += 1
            if ran + queue != accepted:
                return False, (modes, accepted, ran, queue)
            choices = []
            if not closed:
                choices.append((True, attempted, accepted, queue, ran))
            if queue and (drain or not closed):
                i = -1 if lifo else 0
                choices.append((closed, attempted, accepted, queue[:-1] if lifo else queue[1:], ran + (queue[i],)))
            for producer in (0, 2):
                k = producer if producer not in attempted else producer + 1
                if k in attempted or (k > producer and modes[producer] == "S" and producer in queue):
                    continue
                add = () if closed else (k,)
                choices.append((closed, attempted + (k,), accepted + add, queue + add, ran))
            if not choices:
                finished += 1
                if not closed or len(attempted) != 4 or ran != accepted:
                    return False, (modes, attempted, accepted, ran)
            for target in choices:
                edges += 1
                if target not in seen:
                    seen.add(target)
                    pending.append(target)
    return True, (states, edges, finished)


def main():
    ok, counts = dispatch()
    if not ok or dispatch(lifo=True)[0] or dispatch(drain=False)[0]:
        raise RuntimeError(f"review owner dispatch or controls: {counts}")
    print(f"PASS owner dispatch: {counts[0]} states, {counts[1]} edges, {counts[2]} terminal states and two controls")
    if len(set(admission())) != 176:
        raise RuntimeError("review service readiness inputs")
    failed = []
    delayed = []
    for order in schedules():
        expected = "idle" if order.index("Q") < order.index("H") else "recorded" if order.index("Q") < order.index("U") else "inserted"
        if lifecycle(order, observe_immediately=False) != expected:
            delayed.append(order)
        observed = lifecycle(order)
        if observed != expected:
            failed.append(order)
            print(f"FAIL headless shutdown: {order} expected {expected}, observed {observed}")
    if sorted(delayed) != ["HQUS", "QHSU", "QHUS"]:
        raise RuntimeError(f"delayed shutdown control changed: {delayed}")
    if not failed:
        print("PASS headless shutdown: 12 schedules, 3 delayed-shutdown counterexamples")
    return int(bool(failed))


if __name__ == "__main__":
    raise SystemExit(main())
