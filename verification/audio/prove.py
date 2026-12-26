"""Inductive arithmetic obligations for LongClip and the History retry rule.

Z3Py 4.16.0 Solver.check, integer arithmetic and If (reviewed 2026-12-26).
A theorem passes only when its premises are satisfiable and its negation
is unsatisfiable. Negative controls require concrete satisfying assignments.
"""

from z3 import And, Bool, If, Implies, Ints, Not, Or, Reals, Solver, get_version_string, sat, unsat

SPAN = 1_600
SEARCH = 80_000
MIN_HALF = 160_000
MAX_SAMPLES = 600 * 16_000


def verify(name, premises, claim, *, negative=False):
    solver = Solver()
    solver.set(timeout=10_000)
    solver.add(premises)
    if solver.check() != sat:
        raise RuntimeError(f"{name} has inconsistent or undecidable premises")
    solver.add(Not(claim))
    result = solver.check()
    if result != (sat if negative else unsat):
        detail = solver.model() if result == sat else solver.reason_unknown() if result != unsat else "no witness"
        raise RuntimeError(f"{name} failed: {detail}")
    if negative:
        print(f"PASS negative control {name}: {solver.model()}")
    else:
        print(f"PROVED {name}")


def minimum(a, b):
    return If(a <= b, a, b)


def maximum(a, b):
    return If(a >= b, a, b)


def tiles():
    # The proof deliberately permits any energy comparisons (including
    # ties). A winning 100 ms span must stay inside the examined interval.
    lo, hi, best, next_pos = Ints("lo hi best next")
    span = minimum(SPAN, hi - lo)
    interval = And(0 <= lo, lo < hi)
    verify("initial scan is in bounds", interval,
           And(span > 0, lo + span <= hi, lo + 1 <= hi))
    scan = And(interval, lo + 1 <= next_pos, next_pos + span <= hi,
               lo <= best, best < next_pos)
    quiet, energy, previous = Reals("quiet energy previous")
    chosen = If(energy <= quiet, next_pos, best)
    prior_index, = Ints("prior_index")
    # Induction over candidates, compared by computed energy. All earlier
    # candidates have at least the old minimum, and ties precede the winner.
    prior = And(scan, lo <= prior_index, prior_index < next_pos,
                previous >= quiet, Implies(previous == quiet, prior_index <= best))
    new_min = minimum(quiet, energy)
    verify("a scan step preserves the minimum and chooses the latest tie", prior,
           And(previous >= new_min, energy >= new_min,
               Implies(previous == new_min, prior_index <= chosen),
               Implies(energy == new_min, next_pos == chosen)))
    verify("sliding updates read valid samples and preserve candidate bounds", scan,
           And(lo <= next_pos - 1, next_pos - 1 < hi,
               lo <= next_pos + span - 1, next_pos + span - 1 < hi,
               lo <= chosen, chosen < next_pos + 1, chosen + span <= hi,
               hi - (next_pos + 1) < hi - next_pos, next_pos + 1 <= hi))
    cut = maximum(best + span / 2, lo + 1)
    verify("every candidate yields a strictly positive cut inside the search",
           And(interval, lo <= best, best + span <= hi), And(lo < cut, cut <= hi))

    n, w, start, end, i = Ints("samples window start cut index")
    window = And(n >= 0, w > 0, start >= 0, start <= n)
    search = maximum(1, minimum(SEARCH, w / 2))
    stop = start + w
    active = And(window, n - start > w)
    verify("search is contained in the remaining input", active,
           And(start <= stop - search, stop - search < stop, stop < n))
    bounds = And(active, stop - search < end, end <= stop)
    verify("every emitted piece fits and decreases remaining length", bounds,
           And(end - start >= 1, end - start <= w, n - end >= 0, n - end < n - start))

    # Prefix invariant: the multiplicity at any input index is exactly
    # one below start and zero elsewhere. Empty input is included.
    def member(left, right):
        return If(And(left <= i, i < right), 1, 0)

    verify("empty prefix", True, member(0, 0) == 0)
    verify("piece preserves exact prefix coverage", bounds,
           member(0, start) + member(start, end) == member(0, end))
    verify("tail closes the prefix without overlap", And(window, n - start <= w),
           And(n - start <= w, member(0, start) + member(start, n) == member(0, n)))
    verify("skip one sample at a seam", bounds,
           member(0, start) + member(start + 1, end) == member(0, end), negative=True)
    verify("remove minimum progress at window one",
           And(interval, lo <= best, best + span <= hi), lo < best + span / 2, negative=True)
    # 32-bit Windows arithmetic is the narrower of the two implementations.
    # This separate bound covers even the final failed loop condition.
    verify("scanner additions fit signed Int32 at the recording cap",
           And(interval, hi <= MAX_SAMPLES, lo + 1 <= next_pos, next_pos <= hi),
           And(next_pos + span < 2**31, lo + span < 2**31, hi + 1 < 2**31))


def recovery():
    n, cut, pending = Ints("length split pending")
    middle = n / 2
    radius = SEARCH // 2
    can_split = And(n >= 2 * MIN_HALF, pending >= 0)
    verify("recursive search stays strictly inside the piece", can_split,
           And(0 < middle - radius, middle - radius < middle + radius, middle + radius < n))
    split = And(can_split, middle - radius < cut, cut <= middle + radius)
    verify("children partition parent and preserve the outstanding budget", split,
           And(0 < cut, cut < n, cut + (n - cut) == n,
               cut + ((n - cut) + pending) == n + pending,
               (n - cut) + pending < n + pending))
    verify("recovery budget fits signed Int32 at the recording cap",
           And(split, n + pending <= MAX_SAMPLES), cut + (n - cut + pending) < 2**31)
    # An unpadded leaf costs one pass. Each parent runs once and can
    # recurse on at most the two disjoint children.
    left, right = Ints("left_work right_work")
    for depth in (1, 2):
        verify(f"depth {depth} costs at most {depth + 1} passes, with no child padding",
               And(split, left >= 0, right >= 0, left <= depth * cut, right <= depth * (n - cut)),
               And(cut >= 24_000, n - cut >= 24_000, n + left + right <= (depth + 1) * n))

    first, retried = Ints("first_utf16 retry_utf16")
    lengths = And(first >= 0, retried >= 0)
    verify("a shorter split result cannot replace the original",
           lengths, If(retried >= first, retried, first) >= first)
    was_partial = Bool("was_partial")
    partial = Bool("partial_retry")
    replace = Or(Not(partial), And(was_partial, retried > first))
    accepted_partial = And(replace, partial)
    verify("a partial manual retry can only improve a partial by UTF-16 length",
           lengths, And(Implies(accepted_partial, And(was_partial, retried > first)),
                        Implies(And(was_partial, partial, retried > first), replace),
                        Implies(Not(partial), replace)))
    verify("accept equal-length partial retry", And(lengths, first > 0),
           Implies(And(was_partial, partial, retried >= first), retried > first), negative=True)


def join():
    # Each non-silent piece has one of five results. A cancellation exits
    # immediately and is covered by the native scripts. The invariant here
    # applies to each iteration before the final return-or-throw decision.
    seen, missed, size, added = Ints("seen missed size added")
    failed, voice, partial = Bool("failed"), Bool("voice"), Bool("partial")
    previous_error, partial_flag = Bool("previous_error"), Bool("partial_flag")
    invariant = And(seen >= 0, missed >= 0, missed <= seen,
                    partial_flag == (missed > 0), Implies(previous_error, partial_flag),
                    size >= 0, Implies(seen == 0, size == 0))
    inputs = And(added >= 0, Implies(failed, added == 0))
    hole = Or(failed, partial, And(voice, added == 0))
    holes_after = missed + If(hole, 1, 0)
    flag_after = Or(partial_flag, failed, partial, And(added == 0, voice))
    size_after = size + added + If(And(size > 0, added > 0), 1, 0)
    verify("joining one piece preserves the hole flag and accumulated text length",
           And(invariant, inputs),
           And(holes_after <= seen + 1, flag_after == (holes_after > 0),
               size_after >= size + added, Implies(Or(previous_error, failed), flag_after)))
    # For non-silent rows, both copies must independently be eligible. The
    # existing disk transcript can still be older than the current result.
    on_disk_partial = Bool("on_disk_partial")
    on_disk_words = Bool("on_disk_words")
    purge = And(Not(flag_after), on_disk_words, Not(on_disk_partial))
    verify("immediate retention spares partial rows and non-silent rows without disk text",
           And(invariant, inputs, size_after > 0),
           Implies(Or(holes_after > 0, on_disk_partial, Not(on_disk_words)), Not(purge)))
    verify("ignore an empty voiced segment",
           And(invariant, inputs, size > 0, voice, added == 0, Not(failed), Not(partial)),
           Or(partial_flag, failed, partial) == (holes_after > 0), negative=True)


def reindex():
    # Non-silent retry, folder present, distinct results, no concurrent
    # correction, index write succeeds. A refused write leaves the previous
    # readable metadata unchanged. Only the Windows reindex repairs a blank.
    old, new = Ints("prior_length new_length")
    prior_partial, partial = Bool("prior_partial"), Bool("new_partial")
    written, never, windows = Bool("written"), Bool("never"), Bool("windows")
    row = And(old >= 0, new > 0, Implies(prior_partial, old > 0))
    accepted = Or(old == 0, Not(partial), And(prior_partial, new > old))
    # Version 0 is absent, 1 is the old text and 2 is the retry result.
    prior = If(old > 0, 1, 0)
    index = If(accepted, 2, prior)
    disk = If(And(accepted, written), 2, prior)
    disk_partial = If(And(accepted, written), partial, prior_partial)
    after = If(And(windows, disk == 0, index != 0), index, disk)
    removed = And(accepted, never, Not(partial), disk != 0, Not(disk_partial))
    lost = And(accepted, after != index)
    verify("a successful write makes an accepted version survive reindex",
           And(row, accepted, written), after == 2)
    verify("exact condition for losing the accepted version on reindex", row,
           lost == And(accepted, Not(written), Or(Not(windows), old > 0)))
    verify("exact condition for also deleting that version's audio", row,
           And(lost, removed) == And(never, Not(written), old > 0, Not(prior_partial), Not(partial)))
    for platform, bound in (("Mac", Not(windows)), ("Windows", windows)):
        witness = Solver()
        witness.set(timeout=10_000)
        witness.add(row, bound, lost, removed)
        if witness.check() != sat:
            raise RuntimeError(f"Recheck the {platform} refused-write finding")
        print(f"WITNESS {platform} stale metadata allows deletion: {witness.model()}")


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    tiles()
    recovery()
    join()
    reindex()
