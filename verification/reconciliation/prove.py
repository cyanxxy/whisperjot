"""History identity and retry checks. The model treats distinct row IDs as labels."""

from z3 import And, Array, Bools, Distinct, If, Implies, Int, Ints, IntSort, Lambda, Not, Or, Store

from verification.audio.prove import minimum, verify


def identity():
    # A row's primary key and its folder are different pieces of data.
    old, new, indexed, total, aliases = Ints("old new indexed total aliases")
    valid = And(total >= aliases, aliases >= 0)
    # All other folders retain their own rows. A replacement keeps
    # only one association with this folder.
    replacement = total - aliases + 1
    verify("folder replacement preserves the number of unrelated rows", valid,
           And(replacement >= 1, replacement - 1 == total - aliases))
    rows = Array("rows", IntSort(), IntSort())
    folder, key, probe = Ints("folder key probe")
    # -1 means no row. Assume the new ID is unused or already belongs
    # to this folder. The reference replaces all its associations at once.
    fits = And(folder >= 0, Or(rows[new] == -1, rows[new] == folder))
    def reconcile(table):
        return Lambda(key, If(key == new, folder, If(table[key] == folder, -1, table[key])))
    updated = reconcile(rows)
    verify("folder replacement gives exactly one owner", fits,
           (updated[probe] == folder) == (probe == new))
    verify("replacement leaves all other folder associations intact",
           And(fits, rows[probe] >= 0, rows[probe] != folder), updated[probe] == rows[probe])
    verify("repeated folder replacement preserves every row", fits,
           reconcile(updated)[probe] == updated[probe])
    upsert = Store(rows, new, folder)
    verify("primary-key upsert alone can retain a previous owner",
           And(fits, old != new, rows[old] == folder), upsert[old] != upsert[new], negative=True)
    after = aliases + If(old == new, 0, 1)
    verify("upserting a new identity can leave two rows", And(valid, aliases == 1, old != new),
           after == 1, negative=True)
    verify("deleting by identifier leaves the other associations", And(valid, aliases >= 2),
           aliases - 1 > 0)

    # In the queue, a record ID has been selected, but metadata may
    # change after the list query. Legacy entries have no recorded provider.
    selected, eligible, legacy, matches, audio, ready = Bools("selected eligible legacy matches audio ready")
    actual = And(selected, audio, Not(ready), Or(legacy, matches))
    reference = And(actual, indexed == new, eligible)
    candidate = And(selected, audio, Not(ready))
    verify("intact provider mismatch prevents automatic transcription", And(candidate, Not(legacy), Not(matches)),
           Not(actual))
    verify("an intact eligible matching row remains eligible under revalidation",
           And(candidate, indexed == new, eligible, matches), reference)
    salvaged = And(candidate, indexed == old, old != new, legacy, Not(eligible))
    verify("a stale candidate can select a manual-only salvaged row", salvaged, Not(actual), negative=True)
    verify("checking identity and current eligibility excludes a replacement", salvaged, Not(reference))


def budget():
    # The five-attempt rule when each drain selects a single timeout row.
    n, limit = Ints("completed_drains limit")
    normal = minimum(n, limit)
    advance = normal + If(normal < limit, 1, 0)
    verify("ordinary timeout counter saturates inductively", And(n >= 0, limit > 0),
           And(advance == minimum(n + 1, limit), advance <= limit))
    # A stale row remains queued after the replacement becomes exhausted.
    # After one timeout the replacement qualifies too, through attempt four.
    def calls(k):
        return If(k == 0, 0, If(k <= 3, 2 * k - 1, k + 2))
    old = calls(n)
    increment = 1 + If(And(old > 0, old < 5), 1, 0)
    verify("aliased timeout counter starts empty", n == 0, old == 0)
    verify("per-ID selection realizes the aliased timeout recurrence", n >= 0,
           old + increment == calls(n + 1))
    verify("two candidate IDs can spend two attempts in one drain", And(n > 0, n < 3),
           increment <= 1, negative=True)
    verify("stale row can spend a sixth attempt", n == 3, calls(n + 1) <= 5, negative=True)
    verify("the excess persists until a separate time or eligibility check", n >= 4, old > 5)


def retention():
    # Start, reply, sweep, and index rebuild are distinct ordered actions.
    # Only the sweep or an accepted answer can remove the file. The
    # simulated session is old enough for the positive expiry rule.
    start, reply, sweep, rebuild = Ints("start reply sweep rebuild")
    had, partial, success, incomplete, longer = Bools("had partial success incomplete longer")
    days = Int("days")
    valid = And(Distinct(start, reply, sweep, rebuild), start < reply,
                Implies(partial, had), Implies(incomplete, success), Or(days == -1, days == 0, days == 1))

    def eligible(words, part):
        return And(words, Or(days == 1, And(days < 0, Not(part))))

    sent = Not(And(sweep < start, eligible(had, partial)))
    accepted = And(sent, success, Or(Not(incomplete), Not(had), And(partial, longer)))
    words = Or(had, accepted)
    part = If(accepted, incomplete, partial)
    expire = If(sweep < reply, eligible(had, partial), eligible(words, part))
    immediate = And(accepted, days < 0, Not(part))
    remaining = Not(Or(expire, immediate))
    verify("a manual attempt needs audio at start", And(valid, Not(sent)),
           And(had, sweep < start, Not(accepted)))
    verify("a complete transcript cannot regress to a partial one", And(valid, had, Not(partial)),
           And(words, Not(part)))
    verify("without any transcript the source survives", And(valid, Not(words)), remaining)
    verify("never-keep preserves a remaining partial answer", And(valid, days == -1, part), remaining)
    verify("never-keep removes audio once full words exist", And(valid, days == -1, words, Not(part)),
           Not(remaining))
    verify("forever ignores sweep timing", And(valid, days == 0), remaining)
    verify("sweeping between start and reply can leave an accepted retry without its audio",
           And(valid, start < sweep, sweep < reply, accepted, days == 1), remaining, negative=True)


if __name__ == "__main__":
    identity()
    budget()
    retention()
