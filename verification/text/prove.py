"""Alignment, suffix trimming and optional cleanup decisions for WhisperJot.

Z3 checks local induction steps and classifications under their explicit
premises. Run as python -m verification.text.prove.
"""

from z3 import And, Bool, If, Implies, Ints, Not, Or, Solver, get_version_string, sat

from verification.audio.prove import verify


def witness(name, constraints):
    solver = Solver()
    solver.set(timeout=10_000)
    solver.add(constraints)
    if solver.check() != sat:
        raise RuntimeError(f"review counterexample: {name}")
    print(f"WITNESS {name}: {solver.model()}")


def alignment():
    # m,n are remaining token counts. A subsequence that omits either
    # head is bounded by the optimum after skipping that head. Matching
    # both heads is allowed only for equal nonempty keys.
    m, n, diagonal, down, right = Ints("m n diagonal skip_spoken skip_cleaned")
    matched = Bool("equal_nonempty")
    within = And(m > 0, n > 0, 0 <= diagonal, diagonal < m, diagonal < n,
                 0 <= down, down < m, down <= n, 0 <= right, right <= m, right < n)
    # Removing a single position from a common subsequence loses at most
    # its own match. The diagonal is also feasible with either head restored.
    optimum = And(within, diagonal <= down, down <= diagonal + 1,
                  diagonal <= right, right <= diagonal + 1)
    skip = If(down >= right, down, right)
    chosen = If(matched, diagonal + 1, skip)
    verify("an equal head pair is at least as good as either skip", And(optimum, matched),
           And(chosen >= down, chosen >= right))
    verify("each cell is feasible and bounds every first decision", optimum,
           And(0 <= chosen, chosen <= m, chosen <= n,
               chosen >= skip, Implies(matched, chosen >= diagonal + 1),
               Or(chosen == down, chosen == right, And(matched, chosen == diagonal + 1))))
    verify("taking the smaller skip can lose a match", And(optimum, Not(matched), down != right),
           If(down >= right, right, down) == chosen, negative=True)

    # Reconstruct the flags. A match advances both indices, a skip one.
    take_down = And(Not(matched), down >= right)
    m2 = m - If(Or(matched, take_down), 1, 0)
    n2 = n - If(take_down, 0, 1)
    next_cell = If(matched, diagonal, If(take_down, down, right))
    found, best = Ints("matches_so_far initial_optimum")
    step = And(optimum, found >= 0, found + chosen == best)
    verify("traceback advances at least one cursor and never retreats", step,
           And(0 <= m2, m2 <= m, 0 <= n2, n2 <= n, m2 + n2 < m + n))
    verify("traceback keeps the original optimum in matches plus remaining score", step,
           found + If(matched, 1, 0) + next_cell == best)
    verify("omitting a matched flag loses a word", And(step, matched), found + next_cell == best, negative=True)
    remaining, = Ints("remaining_score")
    verify("an exhausted side forces the remaining score to zero",
           And(0 <= remaining, remaining <= m, remaining <= n, Or(m == 0, n == 0), found + remaining == best),
           found == best)

    # Coalescing emits adjacent spans of the original token stream. Byte
    # preservation here starts at tokenization, which is tested separately.
    emitted, buffered, size, offset = Ints("emitted buffered token_size offset")
    append = Bool("same_kind")
    end = emitted + buffered
    boundary = If(append, emitted, end)
    span = If(append, buffered + size, size)
    run = And(emitted >= 0, buffered >= 0, size > 0)
    verify("run coalescing loses no token bytes", run, boundary + span == end + size)
    verify("a byte is in exactly one of the emitted prefix and pending run", run,
           If(And(0 <= offset, offset < boundary), 1, 0)
           + If(And(boundary <= offset, offset < boundary + span), 1, 0)
           == If(And(0 <= offset, offset < end + size), 1, 0))


def trimming():
    # Model a confirmed suffix of tokenized credit words. A nonempty
    # spoken prefix contains at least one character outside the join set.
    total, credit = Ints("token_count credit_count")
    eligible = And(0 < credit, credit <= total)
    cut = Or(credit == total, credit >= 4)
    verify("a short credit can only remove an entire transcript",
           And(eligible, credit < 4), cut == (credit == total))
    verify("a suffix cut always begins inside the token list",
           And(eligible, credit < total, cut), And(total - credit >= 1, total - credit < total))
    leading, content, join = Ints("leading_join_characters body trailing_join_characters")
    prefix = And(eligible, credit < total, cut, leading >= 0, content > 0, join >= 0)
    original = leading + content + join
    actual = original - join
    old = original - leading - join
    expected = leading + content
    verify("trailing-only trim retains the complete prefix", prefix, actual == expected)
    verify("two-sided trim preserves prefix length exactly when there are no leading join characters",
           prefix, (old == expected) == (leading == 0))
    witness("old two-sided trim loses one leading sign on a four-token suffix", And(prefix, leading == 1, content == 2,
            join == 1, credit == 4, total == 5, old < expected))


def windows_gate():
    # One repeated negation spelling. All other words remain and no
    # opener, self-reference, spelling or dictionary rule intervenes.
    base, original, kept = Ints("other_words original_negations retained_negations")
    negation = And(base >= 3, 0 < original, original <= base, 0 <= kept, kept < original)
    lost_set_member = And(original > 0, kept == 0)
    raw, clean = base + original, base + kept
    ratio_ok = And(5 * clean >= raw, 5 * clean <= 8 * raw)
    # Every cleaned word was in the raw text, so containment is one.
    # Keep the previous set-based rule as a counterexample.
    allowed = And(Not(lost_set_member), ratio_ok)
    verify("dropping some negations while keeping one escapes the set check", negation,
           allowed == (kept > 0))
    verify("dropping the sole negation is caught", And(negation, original == 1), Not(allowed))
    witness("one retained not hides one removed not", And(negation, original == 2, kept == 1, allowed))

    # After filler removal and contraction expansion each clause either
    # retains its one negation or has none. Different verbs are fixed in
    # order, so equality of those streams is equality at each position.
    before = Ints("not_call not_write not_sign")
    after = Ints("clean_call clean_write clean_sign")
    clauses = And(*[Or(bit == 0, bit == 1) for bit in before + after])
    equal_stream = And(*[a == b for a, b in zip(before, after)])
    unchanged = Or(And(sum(before) == 0, sum(after) == 0), equal_stream)
    verify("a removed negation always fails the ordered check",
           And(clauses, sum(after) < sum(before)), Not(unchanged))
    verify("moving a negation between clauses fails even at equal counts",
           And(clauses, before[0] != after[0], sum(before) == sum(after)), Not(unchanged))
    verify("counts alone miss a change of clause", And(clauses, sum(before) == sum(after)),
           equal_stream, negative=True)

    # Unchanged surrounding words plus a numeric replacement with one
    # or two content words. Even if none match, containment is >= one half.
    old, new = Ints("old_numeric_tokens new_numeric_tokens")
    numeric = And(base >= 2, 1 <= old, old <= 2, 1 <= new, new <= 2)
    verify("a short numeric substitution stays within both length bounds",
           numeric, And(5 * (base + new) >= base + old, 5 * (base + new) <= 8 * (base + old)))
    verify("two unchanged words suffice to clear containment for one or two substituted tokens",
           numeric, 2 * base >= base + new)
    verify("a containment check alone cannot guarantee an unchanged value",
           numeric, Implies(2 * base >= base + new, old == new), negative=True)

    # Each integer identifies an entire extracted quantity, including
    # sign and unit. No correction marker is present in these examples.
    a, b, x, y = Ints("amount_a amount_b answer_a answer_b")
    ordered = And(a == x, b == y)
    verify("swapping distinct amounts fails the ordered check",
           And(a != b, x == b, y == a), Not(ordered))
    verify("matching the set of amounts can accept a swap",
           And(a != b, Or(ordered, And(a == y, b == x))), ordered, negative=True)

    # Three recorded rejections with no intervening reset, measured in
    # ticks. A trip exactly a day old is already outside the open window.
    first, second = Ints("first_interval second_interval")
    day = 864_000_000_000
    ticks = And(first >= 0, second >= 0)
    count = 1 + If(second < day, 1, 0) + If(first + second < day, 1, 0)
    verify("three rejections disable cleanup exactly inside one day", ticks,
           (count >= 3) == (first + second < day))
    verify("including the one-day equality changes the decision",
           And(ticks, first + second == day), (count >= 3) == (first + second <= day), negative=True)


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    alignment()
    trimming()
    windows_gate()
