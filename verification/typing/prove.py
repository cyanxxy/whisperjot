"""Arithmetic, Unicode boundaries and delivery counts for the Windows writer."""

from z3 import And, Bool, If, Ints, Not, Or, Solver, get_version_string, sat

from verification.audio.prove import verify


def witness(label, guard, violation):
    s = Solver()
    s.set(timeout=10_000)
    s.add(guard, violation)
    if s.check() != sat:
        raise RuntimeError(f"review typing witness: {label}")
    print(f"WITNESS {label}: {s.model()}")


def high(unit):
    return And(0xD800 <= unit, unit <= 0xDBFF)


def low(unit):
    return And(0xDC00 <= unit, unit <= 0xDFFF)


def crlf(a, b):
    return And(a == 13, b == 10)


def forbidden(a, b):
    return Or(And(high(a), low(b)), crlf(a, b))


def chunks():
    n, size, start, j = Ints("length width start j")
    a, b, c = Ints("before next following")
    # Local projection of well-formed UTF-16 at the candidate boundary.
    # A and B may form a surrogate pair. At the end no B or C is read.
    active = And(size > 0, start >= 0, start < n)
    limit = If(start + size < n, start + size, n)
    chars = And(*(And(0 <= v, v <= 65535) for v in (a, b, c)),
                high(a) == low(b), high(b) == low(c))
    more = And(active, limit < n, chars)
    extend = Or(high(a), crlf(a, b))
    end = If(And(limit < n, extend), limit + 1, limit)
    verify("typing makes progress and stays within the input", active,
           And(start < end, end <= n, end - start <= size + 1, n - end < n - start))
    verify("both boundary probes address valid code units", more,
           And(start <= limit - 1, limit - 1 < n, 0 <= limit, limit < n))
    verify("a final chunk ends at the exact input length", And(active, limit == n), end == n)
    verify("only CRLF and surrogate pairs require the extra unit", more,
           (end == limit + 1) == forbidden(a, b))
    verify("one extra unit cannot enter another pair", And(more, extend, end < n),
           Not(forbidden(b, c)))
    verify("keeping the nominal boundary preserves complete pairs", And(more, Not(extend)),
           Not(forbidden(a, b)))
    verify("cut a surrogate pair at full width", And(more, high(a)), Not(forbidden(a, b)), negative=True)
    verify("cut CRLF at full width", And(more, crlf(a, b)), Not(forbidden(a, b)), negative=True)

    def within(left, right):
        return If(And(left <= j, j < right), 1, 0)

    verify("each code unit occurs exactly once in the extended prefix", active,
           within(0, start) + within(start, end) == within(0, end))
    verify("omitting the last unit leaves a hole", active,
           within(0, start) + within(start, end - 1) == within(0, end), negative=True)
    verify("32-unit scanner arithmetic fits Int32 under the stated length cap",
           And(active, size == 32, n <= 2**31 - 32),
           And(start + size <= 2**31 - 1, end <= 2**31 - 1))


def events():
    plain, pairs, single = Ints("ordinary crlf lone_line_breaks")
    shape = And(plain >= 0, pairs >= 0, single >= 0)
    units = plain + pairs * 2 + single
    # The CR of a CRLF is skipped; its LF yields one four-event line break.
    count = 2 * plain + 4 * (pairs + single)
    verify("a nonempty batch needs 2 to 4 events per UTF-16 unit",
           And(shape, units > 0), And(count >= 2 * units, count <= 4 * units))
    verify("a 32-unit batch with an optional extra unit never exceeds 132 events",
           And(shape, units > 0, units <= 33), And(2 <= count, count <= 132))
    verify("normalizing line breaks removes exactly one unit per CRLF", shape,
           plain + pairs + single == units - pairs)
    verify("emitting both halves of CRLF adds line breaks", And(shape, pairs > 0),
           plain + pairs * 2 + single == units - pairs, negative=True)


def recovery():
    n, before, batch, accepted = Ints("length delivered_before batch accepted_units")
    valid = And(n > 0, 0 <= before, 1 <= batch, before + batch <= n, 0 <= accepted, accepted <= batch)
    # Ordinary BMP letters. Each accepted down/up pair delivers one letter.
    # Preserve the old broken count as a control alongside the shipping rule.
    short = And(valid, accepted < batch)
    reported = If(accepted == batch, before + batch, before)
    delivered = before + accepted
    verify("all-or-nothing counts agree with delivered units",
           And(valid, Or(accepted == 0, accepted == batch)), reported == delivered)
    verify("a complete suffix retry covers the original length after zero acceptance",
           And(short, accepted == 0), delivered + n - reported == n)
    verify("the exact excess after a successful short-count retry is the accepted prefix",
           short, delivered + n - reported == n + accepted)
    verify("a proper nonempty prefix cannot be retried in full without duplication",
           And(short, accepted > 0), delivered + n - reported > n)
    witness("first batch duplicating one letter",
            And(short, n == 33, before == 0, batch == 32, accepted == 1), delivered + n - reported == 34)

    # Each key-down delivers one UTF-16 unit even if its release was refused.
    sent, = Ints("accepted_events")
    counts = And(valid, sent >= 0, sent <= 2 * batch)
    consumed = (sent + 1) / 2
    verify("an odd short count includes the pending release's character",
           And(counts, sent % 2 == 1), consumed == sent / 2 + 1)
    verify("retrying the remaining units covers the input once",
           And(counts, accepted == consumed), delivered + n - (before + consumed) == n)
    verify("omit the pending key-down", And(counts, sent % 2 == 1),
           consumed == sent / 2, negative=True)
    # A paste press consists of one or two modifiers followed by the paste
    # key. Only the accepted prefix is released when the press is short.
    mods, down = Ints("modifiers accepted_down")
    partial = And(1 <= mods, mods <= 2, down > 0, down < mods + 1)
    verify("a short nonempty paste press contains only modifiers", partial, down <= mods)
    witness("one accepted modifier without a release", And(partial, mods == 1), down == 1)


def routing():
    must, short, multiline, pasted, typed = (Bool(s) for s in ("paste_only", "short", "multiline", "pasted", "typed"))
    direct = And(Not(must), short, Not(multiline))
    # Here the first attempt either succeeds outright or delivers zero.
    attempt_paste = Not(And(direct, typed))
    fallback = And(attempt_paste, Not(pasted))
    fallback_typing = And(fallback, Not(must))
    verify("paste-only applications always skip the initial typing path", must,
           And(Not(direct), attempt_paste))
    verify("paste-only destinations never take the typing fallback", must, Not(fallback_typing))
    verify("an unguarded fallback would reach a paste-only destination exactly when its paste fails",
           must, fallback == Not(pasted))
    verify("omit the paste-only guard", And(must, short, Not(multiline)),
           Not(And(short, Not(multiline))), negative=True)

    # For single-unit letters there are no boundary extensions. The input
    # stream follows the foreground process independently at every call.
    n, cut = Ints("length split_after_batches")
    batches = (n + 31) / 32
    verify("direct typing can span at most seven batches", And(1 <= n, n <= 200),
           And(1 <= batches, batches <= 7, (batches - 1) * 32 < n, n <= batches * 32))
    switch = And(n > 0, cut > 0, cut < batches)
    verify("each internal focus change leaves two nonempty portions", switch,
           And(0 < cut * 32, cut * 32 < n, n - cut * 32 > 0))
    verify("the first possible split requires at least 33 single-unit letters", switch, n >= 33)
    witness("an unchecked second window can receive a one-unit suffix",
            And(switch, n == 33), n - cut * 32 == 1)


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    chunks()
    events()
    recovery()
    routing()
