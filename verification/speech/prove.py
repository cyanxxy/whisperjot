"""Batch speech gates and the disposition of an unusable answer.

Run python -m verification.speech.prove with Z3Py 4.16.0. Time is measured
in 16 kHz frames. The energy inputs summarize the already computed meter
values. Only an enabled detector returning false is a no-speech verdict.
"""

from itertools import permutations

from z3 import And, Bool, If, Implies, Ints, Not, Or, Reals, Solver, get_version_string, sat

from verification.audio.prove import verify


def witness(label, condition):
    solver = Solver()
    solver.set(timeout=10_000)
    solver.add(condition)
    if solver.check() != sat:
        raise RuntimeError(f"review counterexample: {label}")
    print(f"WITNESS {label}: {solver.model()}")


def cold_load():
    # Two callers (a, b), each with a deadline (A, B) and cancellation
    # (x, y). The one load ends in success or failure (*). Dispatch here
    # means permission to continue to the gate, before scanning for speech.
    def replay(events, success, fault=None):
        state = "cold"
        loads = 0
        pending = set()
        answers = {}
        for index, event in enumerate(events):
            owner = {"A": "a", "x": "a", "B": "b", "y": "b"}.get(event, event)
            if event in "ab":
                if state == "cold":
                    loads += 1
                    state = "loading"
                if state == "loading":
                    pending.add(owner)
                else:
                    answers[owner] = (index, state)
            elif event == "*":
                if state == "loading":
                    state = "ready" if success else "failed"
                    answers.update({name: (index, state) for name in pending})
                    pending.clear()
            elif owner in pending:
                cancelled = event in "xy"
                if fault == "rewait" and not cancelled:
                    continue
                pending.remove(owner)
                status = "cancelled" if cancelled and fault != "dispatch" else "undecided"
                answers[owner] = (index, status)
                if cancelled and fault == "kill":
                    state = "cold"
        return loads, answers

    controls = {"rewait", "dispatch", "kill"}
    count = 0
    for order in permutations("abABxy*"):
        t = {name: index for index, name in enumerate(order)}
        if t["*"] < min(t["a"], t["b"]) or t["a"] > min(t["A"], t["x"]) or t["b"] > min(t["B"], t["y"]):
            continue
        for success in [False, True]:
            # Independent oracle: each waiter settles at the earliest of
            # cancellation, expiry, or a cache hit after load completion.
            expected = {}
            for name, expiry, cancel in [("a", "A", "x"), ("b", "B", "y")]:
                expected[name] = min((t[cancel], "cancelled"), (t[expiry], "undecided"),
                                     (max(t[name], t["*"]), "ready" if success else "failed"))
            if replay(order, success) != (1, expected):
                raise RuntimeError(f"Incorrect detector settlement {order}, success={success}")
            for fault in list(controls):
                if replay(order, success, fault) != (1, expected):
                    controls.remove(fault)
            count += 1
    if controls or count != 960:
        raise RuntimeError(f"Missing detector counterexamples {controls}")
    print(f"PASS cold detector: {count} schedules, 3 negative controls")


def scan():
    # At the first non-quiet chunk (or at the last quiet one), all prior
    # scores are valid and below threshold. A short read invalidates the
    # entire scan before the first score. Infinities are out of range.
    expected, read, prior = Ints("expected_samples read_samples prior_chunks")
    score, = Reals("probability")
    nan = Bool("nan")
    bounds = And(0 <= read, read <= expected, prior >= 0,
                 If(read == 0, prior == 0, prior * 4096 < read))
    last = (prior + 1) * 4096 >= read
    complete = And(expected > 0, read == expected)
    valid = And(Not(nan), score >= 0, score <= 1)
    hit = And(Not(nan), score >= 0.4)
    verdict = If(And(complete, valid), If(hit, 1, If(last, -1, 0)), 0)
    verify("silence requires a complete recording and valid scores through the end", bounds,
           Implies(verdict == -1, And(complete, last, valid, Not(hit))))
    verify("only a valid speech probability can end a scan positively", bounds,
           Implies(verdict == 1, And(complete, valid, hit)))
    verify("a valid first hit needs no further score", And(bounds, complete, valid, hit), verdict == 1)
    verify("using a quiet prefix could discard a recording with an unread tail",
           And(bounds, read > 0, last, valid, Not(hit)), (read > 0) == (verdict == -1), negative=True)
    verify("an unchecked low score or NaN can look silent",
           And(bounds, complete, last, Or(nan, score < 0)), Not(hit) == (verdict == -1), negative=True)
    verify("an unchecked excessive score can look like speech",
           And(bounds, complete, Not(nan), score > 1), hit == (verdict == 1), negative=True)


def historical_batch():
    frames, verdict = Ints("frames verdict")
    enabled, measured, room = Bool("enabled"), Bool("peak_measured"), Bool("room_measured")
    quiet = Bool("peak_below_0_06")
    snr, db = Reals("snr db")
    # Negative, unknown and positive verdicts. Treat the float comparison
    # against 0.06 as an input. A quiet measured peak is also below -40 dB.
    inputs = And(frames >= 0, -1 <= verdict, verdict <= 1, snr >= 0, db >= -120,
                 Implies(And(measured, quiet), db < -40))
    rose = And(room, snr >= 6)
    discard_low = And(quiet, room, Not(rose))
    flat = And(room, snr < 3, db < -40)
    reached_gate = And(frames >= 6400, Not(And(measured, Or(discard_low, flat))))
    sent = And(reached_gate, Not(And(enabled, verdict == -1)))
    positive = And(sent, enabled, verdict == 1)
    verify("micro-clips and explicit no-speech verdicts cannot reach the engine", inputs,
           Implies(Or(frames < 6400, And(enabled, verdict == -1)), Not(sent)))
    verify("unknown detection cannot suppress an eligible recording", And(inputs, reached_gate),
           Implies(Or(Not(enabled), verdict == 0), sent))
    verify("unmeasured level or six dB of separation bypasses both energy discards",
           And(inputs, frames >= 6400, Or(Not(measured), rose)), reached_gate)
    verify("an absent room estimate cannot block transcription",
           And(inputs, frames >= 6400, Not(room)), reached_gate)
    verify("drop unmeasured audio as quiet", And(inputs, frames >= 6400, Not(measured), quiet),
           And(reached_gate, Not(quiet)), negative=True)

    # Answers are already trimmed and checked against the selected
    # languages. The second answer may also throw a transport error.
    first, second = Bool("accepted_first"), Bool("accepted_second")
    repeatable, thrown = Bool("deterministic"), Bool("second_threw")
    again = And(sent, Not(first), Not(repeatable), frames >= 9600)
    error = And(again, thrown)
    insert = And(sent, Or(first, And(again, Not(thrown), second)))
    empty = And(sent, Not(first), Or(Not(again), And(Not(thrown), Not(second))))
    verify("a sent request has exactly one answer class", And(inputs, sent),
           sum(If(x, 1, 0) for x in (error, insert, empty)) == 1)
    verify("a failed second request cannot become silence or insertion", And(inputs, error),
           And(Not(empty), Not(insert)))
    verify("a deterministic engine is never asked twice", And(inputs, sent, repeatable), Not(again))
    verify("a usable first answer is inserted without a resend", And(inputs, sent, first),
           And(insert, Not(again)))
    verify("an unusable answer cannot reach insertion", And(inputs, sent, Not(first), Not(second)),
           Not(insert))
    verify("ignore the error on a failed resend", And(inputs, error, Not(second)),
           Not(And(Not(first), Not(second))), negative=True)

    quiet_by_energy = And(measured, quiet, Not(rose))
    deleted = And(empty, Or(quiet_by_energy, frames < 9600))
    too_noisy = And(empty, Not(deleted), Bool("noise_handling"), room, snr < 8)
    failed = And(empty, Not(deleted), Not(too_noisy))
    expected = And(positive, frames >= 8000, Not(first))
    verify("exact F9a resend gap when a second attempt is available",
           And(inputs, expected, Not(repeatable)), Not(again) == (frames <= 9599))
    verify("all unusable first answers in the short interval lose the recording",
           And(inputs, sent, Not(first), frames >= 8000, frames < 9600),
           And(deleted, Not(again), Not(insert)))
    verify("longer sent clips can be discarded on empty only with a quiet peak and no room estimate",
           And(inputs, empty, frames >= 9600),
           deleted == And(measured, quiet, Not(room)))
    verify("above the threshold a positive verdict and measured room preserve rejected words for retry",
           And(inputs, expected, frames >= 9600, room, empty), Or(failed, too_noisy))
    verify("unmeasured loudness alone cannot discard an empty answer after 600 ms",
           And(inputs, empty, frames >= 9600, Not(measured)), Or(failed, too_noisy))
    witness("speech at half a second loses a usable second answer",
            And(inputs, expected, frames == 8000, Not(quiet), measured, db == -24, Not(room),
                Not(repeatable), second, Not(thrown), deleted))
    witness("positive speech verdict and two unusable answers still lose quiet audio",
            And(inputs, expected, frames == 9600, again, Not(thrown), Not(second), deleted, db == -70))

    n, rank = Ints("window_length rank")
    # Round the tenth-percentile position to the nearest integer, ties up.
    ranked = And(n >= 8, rank == (n - 1 + 5) / 10)
    verify("a single quiet outlier cannot set the room estimate", ranked,
           And(rank >= 1, rank < n))
    verify("the rolling floor uses the nearest tenth-percentile rank with ties up",
           ranked, And(10 * rank - (n - 1) <= 5, (n - 1) - 10 * rank < 5))


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    cold_load()
    scan()
    historical_batch()
