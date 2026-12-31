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
    n, prior, refreshed, extra = Ints("declines position refreshed further_distinct")
    present = And(n >= 1, prior >= 0, prior < n)
    # Remove the refreshed key and append it. Only keys after it shift left.
    moved = If(prior == refreshed, n - 1, If(prior > refreshed, prior - 1, prior))
    verify("refreshing keeps every refusal in bounds and puts the refreshed key last",
           And(present, 0 <= refreshed, refreshed < n),
           And(0 <= moved, moved < n, (moved == n - 1) == (prior == refreshed)))
    verify("appending any number of new refusals preserves the previous positions",
           And(present, extra >= 0), And(0 <= prior, prior < n + extra))
    allowed, = Ints("allowed")
    remaining = If(prior > allowed, prior - 1, prior)
    verify("allowing one word retains every other refusal",
           And(present, 0 <= allowed, allowed < n, prior != allowed),
           And(0 <= remaining, remaining < n - 1))
    # Negative control: the former cap evicts the initial refusal.
    suffix_start = maximum(0, extra + 1 - CAP)
    verify("a bounded skip list cannot promise permanent refusal without Allow",
           And(extra >= 0, extra <= CAP), suffix_start == 0, negative=True)


def identity():
    first, second, before = Ints("first_wrong second_wrong prior_count")
    lower_a, lower_b = Ints("folded_first folded_second")
    same = And(lower_a == lower_b, before == 0)
    # Both corrections have the same kind and right spelling.
    credits = If(lower_a == lower_b, 1, 2)
    verify("one observation of a folded key cannot alone reach threshold",
           same, before + credits < 2)
    unique = If(first == second, 1, 2)
    verify("distinct raw casings can cross the folded threshold in one diff",
           And(same, first != second), before + unique < 2, negative=True)

    # Mac watcher. The diff picks the leftmost edited occurrence in each
    # read. Both occurrences share one evidence key, but have different case.
    left, right, later_left, later_right, declined = Bools("left right later_left later_right declined")
    timed = If(left, 1, If(right, 2, 0))
    later = If(later_left, 1, If(later_right, 2, 0))
    observed = Or(left, right, later_left, later_right)
    first_credit = If(timed != 0, 1, 0)
    total = first_credit + If(And(later != 0, timed == 0), 1, 0)
    allowed = If(declined, 0, total)
    verify("two reads contribute the union of their spelling keys", before == 0,
           allowed == If(And(observed, Not(declined)), 1, 0))
    verify("another insertion promotes exactly when the first supplied evidence",
           Not(declined), (allowed + 1 >= 2) == observed)
    raw = first_credit + If(And(later != 0, timed != later), 1, 0)
    verify("raw watcher identity promotes when the first corrected occurrence changes",
           And(Not(left), right, later_left, later_right), raw < 2, negative=True)


def reset():
    old, readable, writable, replay, confirm = Bools("old readable writable later_change confirm")
    # Even an empty stand-in queues a reset. A later successful write
    # replays it, but only a successful immediate write earns confirmation.
    acknowledged = And(confirm, readable, writable)
    survives = And(old, Not(Or(acknowledged, And(confirm, replay))))
    verify("a cancelled wipe preserves stored evidence", Not(confirm), survives == old)
    verify("an acknowledged reset clears old evidence", acknowledged, Not(survives))
    verify("a later durable change flushes even a deferred reset", And(confirm, replay), Not(survives))
    lost_reset = And(old, Not(Or(acknowledged, And(confirm, readable, replay))))
    verify("skipping reset of an unreadable stand-in leaves the older evidence on replay",
           And(confirm, old, Not(readable), replay), Not(lost_reset), negative=True)
    verify("an unpersisted reset can be lost when closing",
           And(confirm, old, readable, Not(writable), Not(replay)), Not(survives), negative=True)


if __name__ == "__main__":
    age()
    capacity()
    declined()
    identity()
    reset()
