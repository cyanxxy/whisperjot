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


def redaction():
    # One recognized assignment/header in a bounded excerpt. The expected
    # secret consists of one or more atoms. The scanner can stop at the
    # first whitespace only for an unquoted value.
    left, right, first, last, end, atom = Ints("key_gap value_gap first_end value_end line_end atom")
    header, quoted, closed = (Bool(name) for name in ("header", "quoted", "closed"))
    valid = And(left >= 0, right >= 0, first > 0, first <= last, last <= end,
                end + left + right <= 6000, Implies(Not(quoted), first == last),
                Implies(Not(closed), And(quoted, last == end)), atom >= 0, atom < last)
    skip = If(quoted, If(closed, last, end), first)
    verify("no labeled value atom survives before the redaction boundary", valid, atom < skip)
    verify("a complete value does not consume an adjacent safe atom",
           And(valid, closed, end > last), skip <= last)
    verify("ignoring gaps can expose an assignment value", And(valid, Not(header)),
           atom < If(left + right == 0, skip, 0), negative=True)
    verify("requiring a space after a JSON colon exposes compact values",
           And(valid, quoted, header), atom < If(right > 0, skip, 0), negative=True)
    verify("splitting a quoted value on spaces exposes later words",
           And(valid, quoted, closed), atom < first, negative=True)
    verify("requiring a closing quote exposes a clipped credential",
           And(valid, quoted), atom < If(closed, skip, 0), negative=True)
    # A JSON string protects a literal backslash by doubling it, and
    # escapes an internal quote once. Shell escaping doubles those slashes
    # and prepends another to the quote itself.
    literals, = Ints("literal_backslashes")
    embedded = Bool("embedded")
    plain = 2 * literals + If(embedded, 1, 0)
    shell = 2 * plain + 1
    verify("plain and shell-escaped JSON distinguish embedded and closing quotes",
           literals >= 0, And((plain % 2 == 0) == Not(embedded), (shell % 4 == 1) == Not(embedded)))
    verify("testing only odd parity closes a shell-quoted value too early",
           literals >= 0, (shell % 2 == 1) == Not(embedded), negative=True)


def credential_prefix():
    # Token positions after a colon. An unquoted type may have several
    # parts. Only the first top-level boundary matters: quotes opening a
    # value, an unrelated property, a newline or the end of the excerpt.
    # A comma inside balanced type arguments does not end the field.
    first, equals, boundary, end = Ints("first_type_end equals top_level_boundary excerpt_end")
    positions = And(first > 0, first < equals, equals != boundary,
                    equals < end - 1, boundary >= 0, boundary <= end, end <= 6000)
    auth, linked = Bool("auth_scheme"), Bool("connected_type_words")
    rhs = If(And(Not(auth), linked, equals < boundary), equals + 1, 0)
    compound = And(positions, Not(auth), linked, equals < boundary)
    verify("a compound annotation reaches the assigned value within its field",
           compound, And(rhs > first, rhs <= boundary))
    verify("a later field's assignment cannot change the current value start",
           And(positions, boundary < equals), rhs == 0)
    verify("an auth scheme or unconnected identifier ends type lookahead",
           And(positions, Or(auth, Not(linked))), rhs == 0)
    verify("reading only the first type word exposes the assignment",
           compound, first == rhs, negative=True)
    verify("scanning past a neighboring property consumes its value",
           And(positions, boundary < equals), equals + 1 == rhs, negative=True)
    verify("unrestricted type words swallow a separate assignment",
           And(positions, Not(linked), equals < boundary), equals + 1 == rhs, negative=True)

    # A complete quoted label may own several words and spaces on either
    # side of its colon. A matching quoted key already closed before the
    # colon leaves the following quote to open the value.
    before = Bool("label_closed_before_colon")
    opener, quote, separator, gap = Ints("label_opener after_colon argument_separator argument_gap")
    words, width, padding = Ints("label_words delimiter_width padding_after_colon")
    wrapped, stop = Bool("line_wrap"), Bool("closing_delimiter")
    # Offsets start after the colon. The label consumes at least one unit
    # per word, the gaps between words and the opening delimiter.
    explicit = separator != 0  # 1 is a comma, 2 a colon
    argument = padding + width + If(explicit, 1, 0) + gap
    syntax = And(opener >= 0, opener <= 3, quote >= 1, quote <= 3,
                 separator >= 0, separator <= 2, gap >= 0, Implies(wrapped, gap > 0),
                 words > 0, padding >= 0, Or(width == 1, width == 2),
                 2 * words + width + argument < 6000)
    closes = And(Not(before), opener == quote)
    # -1 is no attached value. Zero leaves the JSON opener unconsumed.
    start = If(closes, If(Or(stop, And(wrapped, Not(explicit))), -1, argument), 0)
    attached = And(syntax, closes, Not(stop), Or(explicit, Not(wrapped)))
    verify("the whole label ends before its argument, even with padding or escapes",
           attached, And(start > padding + gap, start < 6000))
    verify("an explicit separator protects a wrapped argument",
           And(syntax, closes, Not(stop), explicit, wrapped), start == padding + width + 1 + gap)
    verify("a bare label cannot own the next line or cross a closing delimiter",
           And(syntax, closes, Or(stop, And(Not(explicit), wrapped))), start == -1)
    verify("a JSON value opener stays in the input for quoted and bare keys",
           And(syntax, Or(before, opener == 0, opener != quote)), start == 0)
    verify("treating the label closer as a value opener can leak the next argument",
           attached, start == 0, negative=True)
    verify("always skipping a quote consumes a JSON value opener",
           And(syntax, opener == 0), start == 1, negative=True)
    verify("checking only the final word misses a multiword label",
           attached, If(words == 1, argument, 0) == start, negative=True)
    verify("requiring a tight colon misses a padded label",
           attached, If(padding == 0, argument, 0) == start, negative=True)
    verify("a hard line stop loses a wrapped explicit argument",
           attached, If(wrapped, -1, argument) == start, negative=True)
    verify("unconditional wrapping drops a safe following line",
           And(syntax, closes, Not(stop), Not(explicit)), start == argument, negative=True)


def adjacent_values():
    # A possible opener touches a word, follows punctuation, or has
    # whitespace on both sides. Count only matching, unescaped delimiters
    # on this line. Pairs before the field must not affect ownership.
    pairs, marks, first, last = Ints("pairs marks first_piece last_piece")
    inside_word = Bool("inside_word")
    spaced, structural, padded = Bool("spaced"), Bool("structural"), Bool("padded")
    valid = And(pairs >= 0, marks >= 0, marks < 6000, first > 0, first < last, last <= 6000,
                Not(And(spaced, structural)))
    opener = And(Not(inside_word), Or(Not(padded), And(Or(spaced, structural), marks % 2 == 0)))
    # Mistaking the opener of a multiword credential for the end of a
    # label would leave all but the first word of the value unprotected.
    consumed = If(opener, first, last)
    previous = And(valid, padded, Or(Not(Or(spaced, structural)), marks == 2 * pairs + 1))
    verify("an apostrophe inside a word cannot split the next value",
           And(valid, inside_word), consumed == last)
    verify("a previous closing quote cannot split a multiword value",
           previous, consumed == last)
    verify("complete earlier values preserve a following padded label",
           And(valid, Not(inside_word), padded, Or(spaced, structural), marks == 2 * pairs), opener)
    verify("accepting a contraction as a label can expose later words",
           And(valid, inside_word, Not(padded)), first == consumed, negative=True)
    verify("ignoring previous delimiters loses the rest of a quoted value",
           And(previous, spaced, Not(inside_word)), first == consumed, negative=True)
    verify("punctuation inside the previous value cannot unconditionally start a label",
           And(previous, structural, Not(inside_word)), first == consumed, negative=True)
    verify("rejecting every padded label after a previous quote loses a real argument",
           And(valid, Not(inside_word), padded, spaced, pairs > 0, marks == 2 * pairs),
           (marks == 0) == opener, negative=True)
    earlier, fresh = Ints("earlier_marks new_marks")
    reset = Bool("line_changed")
    counts = And(earlier >= 0, fresh >= 0, earlier + fresh <= 6000)
    incremental = (If(reset, 0, earlier % 2) + fresh) % 2
    verify("one cursor per delimiter agrees with rescanning the current line",
           counts, incremental == (If(reset, 0, earlier) + fresh) % 2)
    verify("carrying an unmatched delimiter across a line can suppress a real label",
           And(counts, reset), incremental == (earlier + fresh) % 2, negative=True)


if __name__ == "__main__":
    reader()
    ranking()
    chunks()
    dictionary()
    sessions()
    redaction()
    credential_prefix()
    adjacent_values()
