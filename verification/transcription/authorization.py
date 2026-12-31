"""Mac recording selection, authorization around lookup and hint fallbacks.

A resource is a canonical identity here. The Swift/C# destination vector
checks the concrete normalization and digest separately. A dispatch means
the point where the local client hands a request to the transport.
"""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def destinations():
    original, selection, before, after = Ints("recorded selected before_key after_key")
    epoch, initial, final = Ints("selected_epoch before_read after_read")
    legacy, manual, valid, usable, success, provider = Bools(
        "legacy manual valid_resource usable_key success same_provider")
    eligible = Or(manual, And(provider, Or(legacy, original == selection)))
    starts = And(eligible, valid, selection == before, initial == epoch)
    sent = And(starts, usable, selection == after, final == epoch)
    new_owner = If(And(success, sent), selection, original)
    verify("automatic Azure dispatch stays at the recorded destination",
           And(sent, Not(manual), Not(legacy)), And(provider, original == after))
    verify("one send retains both the selected resource and credential generation",
           sent, And(usable, valid, before == after, initial == final, final == epoch))
    verify("a revoked dispatch or unsuccessful Retry cannot transfer ownership",
           Or(Not(success), Not(sent)), new_owner == original)
    verify("changing only the resource prevents automatic dispatch",
           And(provider, Not(manual), Not(legacy), original != selection), Not(sent))
    verify("all checks also permit an ordinary authorized request",
           And(valid, usable, provider, original == selection, selection == before,
               before == after, epoch == initial, initial == final), sent)
    verify("provider-only admission can upload across resources",
           And(provider, Not(manual), Not(legacy), valid, usable, before == after,
               after == selection, epoch == initial, initial == final),
           original == selection, negative=True)
    verify("a pre-lookup check alone can mix resource and key",
           And(starts, usable), And(before == after, initial == final), negative=True)
    verify("an absent key must not be an empty set of headers",
           And(starts, before == after, initial == final), usable, negative=True)
    verify("rebinding a failed manual request can change future automatic admission",
           And(manual, sent, Not(success)), original == selection, negative=True)


def hints():
    # One language retry per vocabulary profile. Re-evaluate authorization
    # at each attempt, even if the form differs only by an omitted hint.
    language, terms, media, first, later = Bools("language terms media key1 key2")
    available = If(language, 2, 1) * If(terms, 2, 1)
    attempts = If(first, If(Or(media, Not(later)), 1, available), 0)
    verify("a media refusal stops both nested fallback levels", And(first, media), attempts == 1)
    verify("revocation before retry prevents another dispatch", Not(later), attempts <= 1)
    verify("only dropping a present hint can lead to additional sends",
           attempts > 1, And(first, later, Or(terms, language), Not(media)))
    verify("at most four posts on ordinary multipart option rejection",
           True, And(attempts >= 0, attempts <= 4))
    verify("treating 415 as an ordinary rejection admits four posts",
           And(media, language, terms, first, later), available < 4, negative=True)
    verify("a cached authorization can outlast the first attempt",
           And(first, Not(later), Not(media)), Implies(first, available == 1), negative=True)


if __name__ == "__main__":
    destinations()
    hints()
