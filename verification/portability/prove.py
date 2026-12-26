"""CSV quoting, import pagination and effective correction semantics.

The field theorem is an induction over atomic text symbols. A symbol
cannot span a quote boundary. Counts use mathematical integers. The import
induction assumes stable key equality and a durable write between pages.
"""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import minimum, verify

CAP = 1000


def quoted():
    # The record splitter toggles on every quote. The field parser consumes
    # a doubled quote in one step and keeps the original character.
    value, delimiter, following, units, quotes = Ints("value delimiter following units quotes")
    quote, cr, lf = 34, 13, 10
    separator = Or(delimiter == 9, delimiter == 44)
    symbol = And(0 <= value, value <= 0x10ffff, separator)

    def toggle(inside, char):
        return If(char == quote, Not(inside), inside)

    def record_break(inside, char):
        return And(Not(inside), Or(char == cr, char == lf))

    def cell(inside, char, lookahead):
        escape = And(inside, char == quote, lookahead == quote)
        boundary = And(Not(inside), char == delimiter)
        return (If(escape, inside, toggle(inside, char)), If(escape, 2, 1),
                If(escape, quote, If(Or(char == quote, boundary), -1, char)), boundary)

    # At field start the quote opens both machines, emitting no text.
    opened, advance, emitted, boundary = cell(False, quote, following)
    verify("opening quote starts one field", separator,
           And(opened, toggle(False, quote), advance == 1, emitted == -1, Not(boundary)))
    width = If(value == quote, 2, 1)
    first = toggle(True, value)
    after = If(width == 2, toggle(first, quote), first)
    verify("escaped content cannot split a record", symbol,
           And(after, Not(record_break(True, value)), Implies(width == 2, Not(record_break(first, quote)))))
    inside, advance, emitted, boundary = cell(True, value, If(width == 2, quote, following))
    verify("one encoded symbol consumes its exact width and restores its value", symbol,
           And(inside, advance == width, emitted == value, Not(boundary)))
    closed, advance, emitted, boundary = cell(True, quote, following)
    end = And(separator, Or(following == delimiter, following == -1, following == cr, following == lf))
    verify("closing quote ends both machines without extra text", end,
           And(Not(closed), Not(toggle(True, quote)), advance == 1, emitted == -1, Not(boundary)))
    verify("a following delimiter terminates the cell", And(end, following == delimiter),
           cell(closed, following, -1)[3])
    verify("only quotes add a content symbol to the encoded length",
           And(symbol, 0 <= quotes, quotes <= units),
           units + quotes + width == units + 1 + quotes + If(value == quote, 1, 0))
    verify("omitting the escape loses a literal quote", And(symbol, following == delimiter),
           cell(True, value, following)[2] == value, negative=True)


def imports():
    # The input stream counts only first occurrences of valid new terms.
    # Duplicates and existing entries do not consume a slot on any pass.
    seen, pages, total = Ints("seen pages total")
    valid, already_seen = Bools("valid already_seen")
    eligible = And(valid, Not(already_seen))
    current = minimum(seen, CAP)
    deferred = seen - current
    take = If(And(eligible, current < CAP), 1, 0)
    leave = If(And(eligible, current >= CAP), 1, 0)
    next_seen = seen + If(eligible, 1, 0)
    verify("a row preserves first-occurrence accounting", seen >= 0,
           And(current + take == minimum(next_seen, CAP), deferred + leave == next_seen - current - take))
    verify("invalid or duplicate rows consume no capacity", And(seen >= 0, Not(eligible)),
           And(take == 0, leave == 0))
    verify("counting overflow duplicates inflates leftOut", And(seen >= CAP, already_seen),
           If(valid, 1, 0) == leave, negative=True)
    remaining = total - minimum(total, CAP * pages)
    accepted = minimum(remaining, CAP)
    legal = And(pages >= 0, total >= 0)
    verify("one more import takes the next page", legal,
           total - remaining + accepted == minimum(total, CAP * (pages + 1)))
    verify("a nonempty remaining page makes strict progress", And(legal, remaining > 0),
           And(accepted >= 1, accepted <= CAP, remaining - accepted >= 0, remaining - accepted < remaining))
    needed = (total + CAP - 1) / CAP
    verify("the exact number of imports covers all unique keys", total >= 0,
           And(needed * CAP >= total, (needed - 1) * CAP < total))
    verify("a completed import is idempotent", And(legal, pages >= needed), accepted == 0)


def behavior():
    explicit, chosen, mixed, phrase, name = Bools("explicit chosen mixed phrase name")
    old = If(explicit, chosen, mixed)
    restored = If(explicit, chosen, Or(mixed, phrase, name))
    verify("explicit casing decisions survive import", explicit, restored == old)
    verify("restoring an unset legacy value can change casing", And(Not(explicit), Not(name)),
           restored == old, negative=True)
    guessed, owner, above = Bools("guessed user_owned_wrong higher_term")
    allowed = Not(And(guessed, Or(owner, above)))
    imported = Not(And(guessed, Or(True, above)))
    verify("explicit misspellings remain eligible when another term matches", Not(guessed),
           And(allowed, imported))
    verify("promoting the matching learned term to CSV ownership can drop a correction",
           And(guessed, Not(owner), Not(above)), allowed == imported, negative=True)


if __name__ == "__main__":
    quoted()
    imports()
    behavior()
