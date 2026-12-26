"""One Gemini interaction, abstracting output pieces by their positions.

One accepted piece can stand for any number of characters. This model checks
the order of pieces, not the spelling or spaces a client uses to join them.
"""

from z3 import And, Bool, If, Implies, Ints, Not, Or, Reals

from verification.audio.prove import verify


def interaction():
    # A reply is classified by the parser before it reaches the loop.
    # An empty nonresumable truncation with no text is a parser failure.
    complete, more, cut, failed, cancelled = range(5)
    result, count, received, length, index = Ints("result count received length index")
    remaining, = Reals("remaining")
    legal = And(count >= 0, count < 5, received >= 0, length >= 0,
                result >= complete, result <= cancelled,
                Implies(count == 0, received == 0),
                Implies(result == cut, length > 0),
                Implies(result >= failed, length == 0))
    send = remaining > 2
    accept = And(send, result <= cut)
    total = received + If(accept, length, 0)
    # Whitespace-only fragments can be nonempty without giving us words.
    prior_words, new_words = Bool("prior_words"), Bool("new_words")
    legal = And(legal, Implies(prior_words, received > 0), Implies(new_words, length > 0))
    words = Or(prior_words, And(accept, new_words))
    abort, error, partial, success, resume = range(5)
    salvage = If(words, partial, error)
    outcome = If(Not(send), salvage,
                 If(result == cancelled, abort,
                    If(result == failed, salvage,
                       If(result == complete, success,
                          If(result == cut, partial, If(count == 4, salvage, resume))))))
    verify("continuation stops after at most five replies", legal,
           Implies(outcome == resume, And(5 - count > 5 - (count + 1), 5 - (count + 1) > 0)))
    verify("only a completed reply gives a complete answer", legal,
           (outcome == success) == And(send, result == complete))
    verify("caller cancellation is distinct from a failed reply", legal,
           (outcome == abort) == And(send, result == cancelled))
    verify("only a resumable reply with another slot continues", legal,
           (outcome == resume) == And(send, result == more, count < 4))
    verify("the two-second guard issues no request and preserves the prefix",
           And(legal, remaining <= 2), And(total == received, outcome == If(prior_words, partial, error)))
    verify("failure after words preserves the partial answer",
           And(legal, result == failed, prior_words), And(total == received, outcome == partial))
    verify("reaching the continuation cap with words keeps a partial answer",
           And(legal, send, result == more, count == 4, words), outcome == partial)
    verify("no invented transcript on an empty failure or exhausted decode",
           And(legal, send, Or(result == failed, And(result == more, count == 4)), Not(words)),
           outcome == error)
    verify("a truncated reply with no token is marked partial",
           And(legal, send, result == cut), And(outcome == partial, total == received + length))
    # Append maps old offsets to themselves and offsets in the new piece to
    # received + offset. Its inverse must cover the entire resulting range.
    prior = And(legal, accept, 0 <= index, index < received)
    fresh = And(legal, accept, 0 <= index, index < length)
    verify("all old offsets remain in the output", prior, index < total)
    verify("new offsets follow all old offsets", fresh,
           And(received <= received + index, received + index < total))
    verify("every output offset has exactly one source", And(legal, accept, 0 <= index, index < total),
           (index < received) != And(0 <= index - received, index - received < length))
    verify("overwriting the prefix loses an old offset", prior, index < length, negative=True)
    verify("allowing a sixth request violates the bound",
           And(legal, send, result == more, count < 5), count + 1 < 5, negative=True)


def budgets():
    budget, elapsed, delay, retry = Reals("budget elapsed delay retry")
    valid = And(budget > 2, elapsed >= 0, elapsed < budget, delay >= 0, delay <= 8)
    enough = And(valid, elapsed + delay < budget)
    verify("a fitting inline wait leaves a positive resend budget", enough,
           0 < budget - (elapsed + delay))
    verify("a resend limited to the remainder fits the initial budget",
           And(enough, retry >= 0, retry <= budget - (elapsed + delay)),
           elapsed + delay + retry <= budget)
    verify("an eight-second cap alone allows a late resend",
           valid, elapsed + delay < budget, negative=True)
    verify("reusing the entire budget can overrun even after a fitting wait",
           And(enough, retry >= 0, retry <= budget), elapsed + delay + retry <= budget, negative=True)


if __name__ == "__main__":
    interaction()
    budgets()
