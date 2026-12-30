"""Screen reader range bounds, hint selection and callback ownership.

Counts use mathematical integers. The range proof assumes valid UTF-16
coordinates whose sums fit the platform index type. The rank proof assumes
one record per folded spelling and a distinct last position for each record.
"""

from z3 import And, Bool, If, Implies, Ints, Not, Or

from verification.audio.prove import maximum, minimum, verify


def reader():
    start, size, cursor, total, title = Ints("start size cursor total title")
    kept = If(title <= 6000, title, 0)
    separator = If(kept > 0, 1, 0)
    budget = maximum(0, 6000 - kept - separator)
    enabled = And(title >= 0, budget > 0)
    verify("title, separator and field share one budget", title >= 0,
           And(kept <= 6000, Implies(budget > 0, kept + separator + budget <= 6000)))
    visible = And(enabled, start >= 0, size > 0, start + size <= total)
    take = minimum(size, budget)
    offset = start + size - take
    verify("visible request stays in the field and retains the end", visible,
           And(offset >= start, offset + take == start + size, take > 0, take <= budget))
    valid = And(enabled, cursor >= 0, cursor <= total)
    before = budget * 3 / 4
    begin = maximum(0, cursor - before)
    length = minimum(budget, total - begin)
    verify("known field length bounds the requested slice", valid,
           And(begin >= 0, length >= 0, length <= budget, begin + length <= total))
    verify("the cursor lies in the closed interval of the slice", valid,
           And(begin <= cursor, cursor <= begin + length))
    verify("an overshooting unknown-length request can shrink to the cursor", And(valid, cursor > 0, before > 0),
           And(0 < cursor - begin, cursor - begin <= before, begin + (cursor - begin) <= total))
    verify("field-only clipping fails the combined character budget",
           And(visible, title == 1, size == 6000), title + minimum(size, 6000) <= 6000, negative=True)


def ranking():
    a, b, c, i, j, k = Ints("first second third lastA lastB lastC")
    x, y, z = (Bool(name) for name in ("shapedA", "shapedB", "shapedC"))
    counts = And(a > 0, b > 0, c > 0, i >= a - 1, j >= b - 1, k >= c - 1, i != j, i != k, k != j)
    first, second, third = a + If(x, 2, 0), b + If(y, 2, 0), c + If(z, 2, 0)

    def above(left, last_left, right, last_right):
        return Or(left > right, And(left == right, last_left > last_right))

    ab, bc = above(first, i, second, j), above(second, j, third, k)
    verify("score and last occurrence give a strict total ordering", counts,
           ab != above(second, j, first, i))
    verify("screen ranking is transitive", And(counts, ab, bc), above(first, i, third, k))
    verify("ties go to the last occurrence", And(counts, first == second), ab == (i > j))
    verify("promoting a lowercase spelling cannot decrease its score",
           And(counts, Not(x)), a + 1 + 2 > first)
    verify("comparing frequency alone can reverse two candidates",
           And(counts, x, Not(y), a < b), Not(ab), negative=True)


def chunks():
    count, index, accepted, eligible = Ints("count index accepted eligible")
    loop = And(0 <= index, index < count, index % 16 == 0, count <= 200,
               0 <= accepted, accepted <= index, accepted < 30)
    end = minimum(index + 16, count)
    step = And(loop, eligible >= 0, eligible <= end - index)
    kept = accepted + minimum(eligible, 30 - accepted)
    verify("each lexicon chunk advances one to sixteen positions", loop,
           And(index < end, end <= count, end <= index + 16))
    verify("a chunk preserves the 30-term invariant", step, And(accepted <= kept, kept <= 30))
    verify("chunked selection preserves the same accepted count as one pass", step,
           kept == minimum(accepted + eligible, 30))
    verify("one chunk decreases the number of remaining chunks", loop,
           (count - end + 15) / 16 == (count - index + 15) / 16 - 1)
    verify("a fresh allowance for each chunk can exceed the term cap", step,
           accepted + minimum(eligible, 30) <= 30, negative=True)


def dictionary():
    own, extras, stars, cap = Ints("own extras stars cap")
    bounds = And(Or(cap == 100, cap == 1000), 0 <= own, own <= cap, 0 <= stars, stars <= own,
                 0 <= extras, extras <= 30)
    fits = own + extras <= cap
    reserved = minimum(extras, minimum(30, maximum(0, cap - stars)))
    selected = If(fits, own, minimum(own, cap - reserved))
    hints = If(fits, extras, reserved)
    verify("term reservation leaves every starred slot intact", bounds,
           And(stars <= selected, selected <= own))
    verify("term reservation fills the available slots without overflow", bounds,
           selected + hints == minimum(cap, own + extras))
    verify("window terms cannot take a starred slot", bounds,
           hints == minimum(extras, cap - stars))
    verify("unconditional reservation can evict starred entries", bounds, cap - extras >= stars, negative=True)

    used, budget, cost = Ints("used budget cost")
    byte_step = And(used >= 0, used <= budget, cost > 0)
    next_used = If(used + cost <= budget, used + cost, used)
    verify("UTF-8 prefix selection preserves the byte budget", byte_step,
           And(used <= next_used, next_used <= budget))
    verify("the first omitted term cannot extend the prefix within budget",
           And(byte_step, next_used == used), used + cost > budget)


def sessions():
    active, source, terms = Ints("active source terms")
    # Zero represents no active owner or no terms. Distinct session IDs are
    # never reused. Each delivery is serialized with starts and cancellation.
    state = And(active >= 0, source > 0, Or(terms == active, terms == 0))
    received = If(active == source, source, terms)
    verify("callback publication preserves the active owner", state,
           Or(received == 0, received == active))
    verify("late reader cannot replace current terms", And(state, active != source), received == terms)
    verify("unguarded publication can cross sessions", And(state, active > source),
           source == active, negative=True)


if __name__ == "__main__":
    reader()
    ranking()
    chunks()
    dictionary()
    sessions()
