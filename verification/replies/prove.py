"""Buffered response consumption and retry bounds. See README for the abstraction."""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import minimum, verify


def phrases():
    # N object entries, M without a string, W with nonblank text,
    # C total code units of retained strings. Other entry types reject.
    n, m, w, c, size = Ints("n missing words units next_length")
    string, voiced = Bools("string nonblank")

    def valid(count, invalid, words, units):
        return And(count >= 0, invalid >= 0, invalid <= count,
                   words >= 0, words <= count - invalid, units >= words)

    verify("phrase scan begins with no text or errors", And(n == 0, m == 0, w == 0, c == 0),
           valid(n, m, w, c))
    prefix = valid(n, m, w, c)
    item = And(size >= 0, Implies(voiced, And(string, size > 0)))
    next_bad = m + If(string, 0, 1)
    next_words = w + If(voiced, 1, 0)
    next_units = c + If(string, size, 0)
    verify("phrase accounting is inductive", And(prefix, item),
           valid(n + 1, next_bad, next_words, next_units))
    verify("an absent field is never repaired by a later valid phrase", And(prefix, item, m > 0),
           next_bad > 0)
    verify("the count of emitted phrases advances only for a string", And(prefix, item),
           n + 1 - next_bad == n - m + If(string, 1, 0))
    verify("retaining every phrase is equivalent to zero missing fields", prefix,
           (n - m == n) == (m == 0))
    verify("filtering can turn malformed input into empty output", And(prefix, n > 0, n == m),
           n - m > 0, negative=True)
    verify("nonblank output does not imply a complete phrase array", And(prefix, w > 0),
           m == 0, negative=True)


def framing():
    length, cursor, whitespace = Ints("bytes consumed trailing_whitespace")
    parsed, string = Bools("object_present has_transcript")
    valid = And(cursor > 0, length >= cursor, 0 <= whitespace, whitespace <= length - cursor)
    prefix = And(parsed, string)
    strict = And(prefix, cursor + whitespace == length)
    verify("whole document acceptance excludes remaining non-whitespace data", And(valid, strict),
           length - cursor - whitespace == 0)
    verify("whole and prefix acceptance agree on whitespace suffixes", And(valid, length == cursor + whitespace),
           strict == prefix)
    verify("prefix acceptance can ignore a second value", And(valid, prefix, length == cursor + 2, whitespace == 0),
           strict, negative=True)


def retry():
    # Stage outcomes: 0 complete, 1 empty, 2 transient, 3 permanent.
    a, b, d, frames = Ints("primary retry second_chance frames")
    valid = And(*(And(0 <= v, v <= 3) for v in (a, b, d)), frames >= 6400)
    retrying = a == 2
    primary = If(retrying, b, a)
    second = And(primary == 1, frames >= 9600)
    answer = If(second, d, primary)
    calls = 1 + If(retrying, 1, 0) + If(second, 1, 0)
    verify("unhinted service invokes at most three engine attempts", valid, And(calls >= 1, calls <= 3))
    verify("three attempts require a transient followed by an empty reply", valid,
           (calls == 3) == And(a == 2, b == 1, frames >= 9600))
    verify("permanent primary error is not retried", And(valid, a == 3), And(calls == 1, answer == 3))
    verify("failed second chance preserves failure class", And(valid, second, d >= 2), answer == d)
    verify("empty short response and malformed short response are distinct",
           And(valid, frames < 9600, a == 2, b == 2), And(answer == 2, calls == 2))
    verify("a malformed reply classified as empty can suppress the retry",
           And(valid, frames < 9600, a == 1), calls == 2, negative=True)

    drains, attempts = Ints("reconnects attempts")
    before = And(drains >= 0, attempts == minimum(drains, 5))
    after = attempts + If(attempts < 5, 1, 0)
    verify("one intact failing row saturates at five reconnect attempts", before, after == minimum(drains + 1, 5))
    verify("two sends per failure imply a twelve-send cap", before, 2 * (1 + attempts) <= 12)
    verify("misclassifying a permanent format refusal spends additional sends", before,
           2 * (1 + attempts) == 1, negative=True)


if __name__ == "__main__":
    phrases()
    framing()
    retry()
