"""Exact real seconds for the retry and continuation guards, plus latch induction.

Z3Py 4.16.0. No floating-point, timer fidelity, scheduling or network assumptions
beyond the explicit premises of each check. See README.md for source bindings.
"""

from z3 import And, Bool, If, Implies, Ints, Not, Or, Real, Reals

from verification.audio.prove import maximum, verify


def waits():
    audio, before, hint, slip, cost = Reals("audio before hint slip cost")
    deadline = 30 + audio / 4
    domain = And(0 <= audio, audio <= 600)
    verify("per-request ceiling exceeds every budget up to the recording cap", domain,
           And(30 <= deadline, deadline <= 180, deadline < 600))
    admitted = And(domain, before >= 0, hint >= 0, hint <= 8,
                   before + hint < deadline, slip >= 0)
    woke = before + hint + slip
    left = maximum(0, deadline - woke)
    verify("zero retry budget exactly characterizes losing all slack to wake delay", admitted,
           (left == 0) == (slip >= deadline - before - hint))
    verify("an admitted wait can wake after the original request expires",
           And(admitted, audio == 8, hint == 1, slip < 1), woke < deadline, negative=True)
    verify("a retry started with positive time and completed within it respects the original bound",
           And(admitted, left > 0, 0 <= cost, cost <= left),
           And(woke < deadline, woke + cost <= deadline))
    verify("a nonnegative retry budget alone cannot enforce the send cutoff",
           And(admitted, left >= 0), woke < deadline, negative=True)
    verify("the exact equality boundary has no slot even for a punctual wake",
           And(domain, before >= 0, 0 <= hint, hint <= 8, before + hint == deadline, slip == 0),
           And(woke >= deadline, left == 0))
    a, b, c = Reals("first retry recovery")
    separate = And(domain, audio >= 2, a >= 0, b >= 0, c >= 0,
                   a <= deadline, b <= deadline, c <= deadline)
    elapsed = a + b + c + 0.5
    verify("three individually bounded attempts plus one punctual backoff fit 540.5 seconds",
           separate, elapsed <= 540.5)
    verify("per-request budgets do not bound a three-attempt sequence by one deadline",
           And(separate, audio == 8, a < deadline, b < deadline, c < deadline),
           elapsed <= deadline, negative=True)


def rounds():
    budget, elapsed, change, step, origin = Reals("budget elapsed change step origin")
    valid = And(30 <= budget, budget <= 180, elapsed >= 0, step >= 0)
    wall = budget - ((origin + elapsed + change) - origin)
    steady = budget - elapsed
    verify("constant clock offset has no effect on a round", And(valid, change == 0),
           And(wall == steady, wall <= budget))
    verify("a forward adjustment can only reduce the remaining time", And(valid, change > 0),
           And(wall < steady, Implies(wall > 2, steady > 2)))
    verify("a backward adjustment can only expand the remaining time", And(valid, change < 0),
           And(wall > steady, Implies(steady > 2, wall > 2)))
    verify("a subsecond forward adjustment can suppress a legal continuation",
           And(valid, steady > 2, change > 0, change < 1), wall > 2, negative=True)
    verify("a subsecond backward adjustment can admit an otherwise stopped continuation",
           And(valid, steady <= 2, change < 0, change > -1), wall <= 2, negative=True)
    verify("any on-time round on a steady clock preserves the cumulative time bound",
           And(valid, steady > 2, step <= steady),
           And(0 <= budget - (elapsed + step), budget - (elapsed + step) <= steady))
    verify("a backward jump can grant a budget larger than the starting one",
           And(valid, elapsed > 0, change < 0), wall <= budget, negative=True)


def profiles():
    # The last entered round bounds total time even after four earlier
    # rounds. Windows Gemini grants BOTH sends the original remainder.
    budget, before, first, hint, second = Reals("budget before first hint second")
    remaining = budget - before
    duration = before + first + hint + second
    legal = And(budget >= 30, budget <= 180, before >= 0, remaining > 2,
                0 <= first, first <= remaining, 0 <= second, second <= remaining,
                0 <= hint, hint <= 8)
    verify("one punctual Gemini profile with a rearmed timer fits twice the budget plus eight",
           legal, duration <= 2 * budget + 8)
    verify("an interaction may overrun even when the retry hint is zero",
           And(legal, budget == 32, first < remaining, second < remaining, hint == 0),
           duration <= budget, negative=True)
    # Three passes times three vocabulary choices times two language
    # choices (verification/hints). Pad unused positions with zero.
    parts = [Real(f"profile_{n}") for n in range(18)]
    total = sum(parts) + 0.5
    for label, cap in [("shared", budget), ("rearmed", 2 * budget + 8)]:
        bounds = And(budget >= 30, budget <= 180, *[And(0 <= p, p <= cap) for p in parts])
        verify(f"all eighteen {label} profiles fit their composed envelope",
               bounds, total <= 18 * cap + 0.5)
    verify("the two 31-second replies per profile violate the shared bound",
           And(budget == 32, *[p == 62 for p in parts]), total <= 18 * budget + 0.5, negative=True)


def arbitration():
    # 0 = empty. Resolving with work, timer, or cancellation stores a
    # nonzero result. The waiter is unique and the actor serializes writes.
    old, new, later = Ints("old new later")
    parked = Bool("parked")
    state = And(0 <= old, old <= 3, 1 <= new, new <= 3, 1 <= later, later <= 3,
                Implies(parked, old == 0))

    def resolve(value, contender):
        return If(value == 0, contender, value)

    result = resolve(old, new)
    verify("a first resolution makes a value available to a future waiter", And(state, old == 0),
           And(result == new, result > 0))
    verify("any further resolution preserves the first stored answer", And(state, old != 0),
           result == old)
    verify("a parked waiter and a later read agree after another resolution", And(state, parked),
           resolve(result, later) == new)
    verify("allowing replacement can split the parked and subsequent answers",
           And(state, parked), later == new, negative=True)
    # A signalled caller and a terminal reply can coexist when the transport
    # does not throw. Derive which action is permitted under each rule.
    signalled, threw, final, another = [Bool(k) for k in ("signalled", "threw", "final", "another")]
    allowed = And(Not(threw), Or(final, another))
    safe = And(Not(signalled), allowed)
    cooperative = Implies(signalled, threw)
    verify("a cooperative abort rules out success and resumption",
           And(cooperative, signalled), Not(allowed))
    verify("checking the caller at acceptance agrees with cooperative transport",
           cooperative, safe == allowed)
    verify("checking only thrown cancellation admits buffered success or resumption",
           And(signalled, Not(threw)), Not(allowed), negative=True)


if __name__ == "__main__":
    waits()
    rounds()
    profiles()
    arbitration()
