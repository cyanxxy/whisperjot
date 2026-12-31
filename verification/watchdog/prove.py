"""Ranking function for graph restarts and first-buffer ownership."""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def ownership():
    current, armed, delivered, seen, packets = Ints("current armed delivered seen packets")
    stopping, running, source = Bools("stopping running source")
    valid = And(current >= 1, armed >= 1, armed <= current, 0 <= delivered,
                delivered <= current, 0 <= seen, seen <= packets)
    watching = And(Not(stopping), armed == current)
    first = And(watching, delivered < armed)
    stall = And(watching, packets == seen)
    config = And(Not(stopping), source, Not(running))
    verify("stop vetoes first, stall and configuration rebuilds", And(valid, stopping),
           Not(Or(first, stall, config)))
    verify("superseded generation cannot cause a timeout", And(valid, armed < current),
           Not(Or(first, stall)))
    verify("current-generation delivery prevents first timeout", And(valid, delivered == current),
           Not(first))
    verify("later callback prevents stall at that check", And(valid, seen < packets), Not(stall))
    verify("a stale or running graph cannot request config rebuild",
           And(valid, Or(Not(source), running)), Not(config))
    previous, = Ints("previous")
    verify("delivery during start belongs to the generation later armed",
           And(valid, previous >= 0, current == previous + 1, delivered == previous + 1,
               armed == current), Not(first))
    verify("callback credited before advancing the generation",
           And(valid, Not(stopping), current == armed, delivered == current - 1),
           Not(first), negative=True)


def progress():
    first, stalls, changes, max_first, max_stalls, max_changes = Ints(
        "first stalls changes first_limit stall_limit change_limit")
    credited, next_credit, change = Bools("credited next_credit change")
    valid = And(0 <= first, first <= max_first, 0 <= stalls, stalls <= max_stalls,
                0 <= changes, changes <= max_changes, Implies(credited, first == 0))

    def rank(got, f, s, c):
        return ((max_first + 1) * (max_stalls - s + max_changes - c)
                + If(got, 0, max_first - f))

    score = rank(credited, first, stalls, changes)
    budget = (max_first + 1) * (max_stalls + max_changes + 1)
    verify("remaining graph rank stays inside the starting budget", valid,
           And(score >= 0, score < budget))
    verify("production limits allow at most 24 starts under timely credit",
           And(valid, max_first == 2, max_stalls == 2, max_changes == 5), score + 1 <= 24)

    restart = If(change, changes < max_changes, If(credited, stalls < max_stalls, first < max_first))
    consume_first = And(Not(change), Not(credited))
    new_first = If(next_credit, 0, first + If(consume_first, 1, 0))
    new_stalls = stalls + If(And(Not(change), credited), 1, 0)
    new_changes = changes + If(change, 1, 0)
    step = And(valid, restart)
    verify("timely graph step preserves all three budgets", step,
           And(0 <= new_first, new_first <= max_first, Implies(next_credit, new_first == 0),
               0 <= new_stalls, new_stalls <= max_stalls, 0 <= new_changes, new_changes <= max_changes))
    verify("every timely restart strictly reduces remaining rank", step,
           rank(next_credit, new_first, new_stalls, new_changes) < score)
    # Negative control: advancing after start can clear the previous
    # generation's retries while leaving the new graph uncredited.
    early = And(step, consume_first, Not(next_credit), first == 0)
    verify("early delivery can leave graph rank unchanged",
           early, rank(False, 0, new_stalls, new_changes) < score, negative=True)


def coverage():
    frames, width, missed, emitted = Ints("frames width missed emitted")
    valid = And(frames > 0, width > 0)
    centers = 1 + (frames - 1) / width
    verify("a short tail consumes one final center at any positive chunk width", valid,
           And((centers - 1) * width < frames, frames <= centers * width))
    # Each successful window has exactly one emission, each failed one
    # has none. This assumption is checked at the pinned source boundary.
    counts = And(valid, missed >= 0, missed <= centers, emitted == centers - missed)
    verify("all successful updates drained exactly covers all centers",
           counts, (emitted == centers) == (missed == 0))
    verify("nonempty output after a skipped center can lose words",
           And(counts, emitted > 0), missed == 0, negative=True)
    job, other, samples, other_samples = Ints("job other length other_length")
    verify("a failure keyed by length can disable boosting on an unrelated clip",
           And(job != other, samples > 0, other_samples > 0), samples != other_samples, negative=True)


if __name__ == "__main__":
    ownership()
    progress()
    coverage()
