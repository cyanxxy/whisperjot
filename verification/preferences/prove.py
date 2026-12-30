"""Preference publication, toggle replay and audio lifetime over exact integers."""

from z3 import And, BitVecs, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import maximum, minimum, verify


def publication():
    latest, applied, delivered, older = Ints("latest applied delivered older")
    valid = And(0 <= applied, applied <= latest, 0 <= delivered, delivered <= latest)
    # Reading on the owner serializes the effects. If a newer user edit
    # already posted its hook change, a delayed worker reads that edit too.
    # Otherwise its post goes first and the user's later one supersedes it.
    key_before, key_after, worker_first = Bools("key_before key_after worker_first")
    worker_read = If(worker_first, key_before, key_after)
    final = If(worker_first, key_after, worker_read)
    verify("owner reads leave the new key active in either callback order", True, final == key_after)
    verify("posting a captured key after a user edit can revert the hook",
           Not(worker_first), If(worker_first, key_after, key_before) == key_after, negative=True)
    # A full-snapshot subscriber can retain a high-water mark. This
    # reference rule assumes a version attached at publication, before
    # the file operation and before callbacks can run out of order.
    next_applied = maximum(applied, delivered)
    verify("monotone subscriber preserves publication bounds", valid,
           And(applied <= next_applied, next_applied <= latest))
    verify("the last version wins once it arrives", And(valid, delivered == latest), next_applied == latest)
    verify("any older callback after convergence leaves the newest version active",
           And(valid, applied == latest), next_applied == latest)
    verify("version ordering is independent of callback order",
           And(valid, 0 <= older, older <= latest),
           maximum(next_applied, older) == maximum(maximum(applied, older), delivered))
    verify("blind delivery can revert a settled consumer", And(valid, applied == latest),
           delivered == applied, negative=True)


def controls():
    selected, capable, later = Bools("selected capable later")
    rendered = And(selected, capable)
    verify("supported toggle shows exactly its stored choice", capable, rendered == selected)
    verify("an unavailable toggle need not represent the user's choice",
           And(selected, Not(capable)), rendered == selected, negative=True)
    # Seven displayed preferences, one bit per control. A deferred edit
    # must change exactly the chosen field on the actual disk image.
    baseline, mask, second = BitVecs("baseline mask second", 7)
    one = And(mask != 0, (mask & (mask - 1)) == 0)
    def set_field(bits, field, on):
        return If(on, bits | field, bits & ~field)
    restored = set_field(baseline, mask, selected)
    verify("a captured switch preserves every unrelated stored bit", one,
           And((restored & ~mask) == (baseline & ~mask), ((restored & mask) != 0) == selected))
    verify("replaying distinct switch assignments commutes",
           And(one, second != 0, (second & (second - 1)) == 0, (second & mask) == 0),
           set_field(restored, second, later) == set_field(set_field(baseline, second, later), mask, selected))
    verify("replaying from a disabled control can change the stored choice",
           And(one, selected, Not(capable)), set_field(baseline, mask, rendered) == restored, negative=True)
    low, raw, high = Ints("low raw high")
    clamped = maximum(low, minimum(raw, high))
    verify("idle delay has both bounds", low <= high, And(low <= clamped, clamped <= high))
    verify("reopening a clamped delay preserves it", low <= high,
           maximum(low, minimum(clamped, high)) == clamped)

    first, second, enabled, pending = Bools("first_key second_key enabled pending")
    same = first == second
    # Two equivalence classes suffice for the binding comparison.
    eligible = And(pending, same, enabled)
    verify("changing the binding or opting out rules out an eligible pair",
           Or(Not(same), Not(enabled)), Not(eligible))
    verify("pending phase alone admits an unintended lock",
           And(pending, Not(enabled)), pending == eligible, negative=True)


def retention():
    age, days, old_days = Ints("age_seconds days old_days")
    raw, silent, partial = Bools("transcribed silent partial")
    valid = And(age >= 0, Implies(partial, raw))

    def remove(policy):
        cutoff = If(policy < 0, -60, policy * 86400)
        return And(policy != 0, age > cutoff, Or(raw, silent), Not(And(partial, policy < 0)))

    verify("untranscribed non-silent audio survives every retention value",
           And(valid, Not(raw), Not(silent)), Not(remove(days)))
    verify("never keep preserves partial results", And(valid, days < 0, partial), Not(remove(days)))
    verify("keep forever excludes deletion", And(valid, days == 0), Not(remove(days)))
    verify("short rows created under a positive retention are protected through the exact cutoff",
           And(valid, days > 0, age <= days * 86400), Not(remove(days)))
    verify("longer positive retention cannot add a deletion",
           And(valid, days > old_days, old_days > 0), Implies(remove(days), remove(old_days)))
    verify("the per-file recheck admits only deletions allowed by the live policy",
           valid, Implies(And(old_days == days, remove(old_days)), remove(days)))
    verify("a stale never-keep job can erase a new recording",
           And(valid, age == 0, old_days == -1, days >= 0, raw, Not(partial)),
           remove(old_days) == remove(days), negative=True)
    verify("for a fresh complete recording only a negative setting removes audio",
           And(valid, age == 0, raw, Not(partial)), remove(days) == (days < 0))


if __name__ == "__main__":
    publication()
    controls()
    retention()
