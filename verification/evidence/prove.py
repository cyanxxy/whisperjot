"""Age, capacity, per-observation credit and persistence of learning evidence.

A pending spelling has one sighting. Ages are nonnegative elapsed milliseconds.
Ranks refer to the stable order from oldest to newest, including the batch
just observed. Each spelling key occurs at most once in the batch model.
"""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import maximum, minimum, verify

CAP = 200
MONTH = 30 * 86_400_000


def age():
    seen, now, later = Ints("seen now later")
    step = And(seen <= now, now <= later)
    keep = now - seen <= MONTH
    verify("a sighting at exactly 30 days remains eligible", And(step, now == seen + MONTH), keep)
    verify("expiry cannot reverse under a monotone clock", And(step, Not(keep)), later - seen > MONTH)
    verify("refreshing an expired sighting starts a full new interval",
           And(step, Not(keep), later <= now + MONTH), And(later - seen > MONTH, later - now <= MONTH))
    verify("using a strict cutoff removes the last eligible millisecond",
           step, (now - seen < MONTH) == keep, negative=True)


def capacity():
    initial, expired, repeat, fresh = Ints("initial expired repeat fresh")
    live = initial - expired
    legal = And(0 <= initial, initial <= CAP, 0 <= expired, expired <= initial,
                repeat >= 0, repeat <= live, fresh >= 0, repeat + fresh <= 3)
    # A repeat promotes and clears a singleton. New keys create singletons.
    total = live - repeat + fresh
    discarded = maximum(0, total - CAP)
    retained = total - discarded
    verify("each promotion consumes exactly one old and one new sighting",
           legal, live + fresh + repeat == retained + discarded + 2 * repeat)
    verify("at most three pending keys can be evicted per observation", legal,
           And(0 <= discarded, discarded <= fresh, discarded <= 3))
    verify("the pending list stays bounded", legal, And(retained == minimum(total, CAP), 0 <= retained, retained <= CAP))
    a, b = Ints("older newer")
    ordered = And(legal, 0 <= a, a < b, b < total)
    verify("evicting an oldest prefix cannot keep an older key over a newer one",
           ordered, Implies(a >= discarded, b >= discarded))
    verify("stable suffix positions are distinct and in bounds", And(ordered, a >= discarded),
           And(0 <= a - discarded, a - discarded < b - discarded, b - discarded < retained))
    verify("evicting before a repeat can discard the needed sighting",
           And(legal, repeat > 0, fresh > 0), maximum(0, live + fresh - CAP) == discarded, negative=True)


def declined():
    n, prior, extra = Ints("declines position further_distinct")
    # A repeated decline removes its previous occurrence before appending.
    present = And(n >= 1, n <= CAP, prior >= 0, prior < n)
    verify("refreshing a declined key preserves size and puts it last", present,
           And(minimum(n - 1 + 1, CAP) == n, n - 1 >= prior))
    absent = And(n >= 0, n <= CAP)
    count = minimum(n + 1, CAP)
    verify("the newest decline always fits", absent, And(1 <= count, count <= CAP))
    # Start with only the target. Each further decline here has a new key.
    suffix_start = maximum(0, extra + 1 - CAP)
    verify("a refusal survives exactly 199 further distinct declines",
           extra >= 0, (suffix_start == 0) == (extra < CAP))
    verify("a bounded skip list cannot promise permanent refusal without Allow",
           And(extra >= 0, extra <= CAP), suffix_start == 0, negative=True)


def identity():
    first, second, before = Ints("first_wrong second_wrong prior_count")
    lower_a, lower_b = Ints("folded_first folded_second")
    same = And(lower_a == lower_b, before == 0)
    # Both corrections have the same kind and right spelling. The diff
    # deduplicates raw pairs, while the accumulator folds the wrong form.
    unique = If(first == second, 1, 2)
    verify("two identical pairs in one diff cannot alone reach threshold",
           And(same, first == second), before + unique < 2)
    verify("distinct raw casings can cross the folded threshold in one diff",
           And(same, first != second), before + unique < 2, negative=True)


def reset():
    old, readable, writable, replay, confirm = Bools("old readable writable later_change confirm")
    # A successful unrelated write persists a dirty in-memory value. With
    # an unreadable initial document, Reset of the empty stand-in is a no-op.
    reset_recorded = And(confirm, readable, old)
    survives = And(old, Not(And(reset_recorded, Or(writable, replay))))
    verify("a cancelled wipe preserves stored evidence", Not(confirm), survives == old)
    verify("a readable writable reset clears old evidence", And(confirm, readable, writable), Not(survives))
    verify("a later durable change flushes an in-memory reset", And(confirm, readable, replay), Not(survives))
    verify("resetting an unreadable stand-in leaves the older evidence on replay",
           And(confirm, old, Not(readable), replay), Not(survives), negative=True)
    verify("an unpersisted reset can be lost when closing",
           And(confirm, old, readable, Not(writable), Not(replay)), Not(survives), negative=True)


if __name__ == "__main__":
    age()
    capacity()
    declined()
    identity()
    reset()
