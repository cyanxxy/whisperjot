"""Inductive arithmetic for the single-writer resumable model installers."""

from z3 import And, Bool, If, Implies, Ints, Not, Or, get_version_string

from verification.audio.prove import verify

PIECE = 8 << 20
ATTEMPTS = 3


def check():
    total, have, received, failed, index, offset = Ints("total have received failures index offset")
    active = And(total > 0, have >= 0, have < total, failed >= 0, failed < ATTEMPTS)
    through = If(total < have + PIECE, total, have + PIECE) - 1
    verify("an active fetch requests a nonempty in-bounds interval", active,
           And(have <= through, through < total, through - have + 1 <= PIECE))
    verify("request addition fits signed 64 bits for a bounded model",
           And(active, total <= 2**63 - PIECE), have + PIECE <= 2**63 - 1)
    verify("inclusive end without subtraction can exceed the pin", active,
           through + 1 < total, negative=True)

    # Assume a 206 has the requested starting offset and immutable bytes
    # from that position in the expected file. It may be a short piece.
    partial = And(active, received > 0, have + received <= total, offset == have)
    saved = have + received
    verify("each accepted range advances by at least one byte", partial,
           And(have < saved, saved <= total))
    verify("appended suffix has the expected file coordinates",
           And(partial, have <= index, index < saved),
           And(0 <= index - have, index - have < received, offset + (index - have) == index))
    verify("dropping the range start guard can repeat earlier bytes",
           And(active, received > 0, offset >= 0, offset < have, have + received <= total),
           offset == have, negative=True)

    def contains(left, right):
        return If(And(left <= index, index < right), 1, 0)
    verify("appending preserves a single continuous prefix at every index", partial,
           contains(0, have) + contains(have, saved) == contains(0, saved))
    verify("the completed prefix has exactly the pinned length", And(partial, saved >= total), saved == total)
    verify("an oversize range cannot pass the remaining length check",
           And(active, received > total - have), Not(saved <= total))

    # The rank is a budget in number of responses. A productive response
    # reduces the remaining file length, which pays for resetting failures.
    def rank(size, errors):
        return ATTEMPTS * (total - size) - errors
    verify("the transfer rank is positive before the next request", active, rank(have, failed) > 0)
    verify("a refusal preserving the file consumes one rank unit", active,
           rank(have, failed + 1) == rank(have, failed) - 1)
    verify("each advancing response decreases rank despite resetting failures", partial,
           rank(saved, 0) < rank(have, failed))
    verify("the last attempt must terminate or progress under the advancing contract",
           And(active, failed == ATTEMPTS - 1, received >= 0, saved <= total),
           Or(And(received == 0, failed + 1 == ATTEMPTS), And(received > 0, rank(saved, 0) < rank(have, failed))))
    verify("allowing an empty range invalidates the ranking argument", active,
           rank(have, 0) < rank(have, failed), negative=True)

    # A full-body response always restarts at zero. If it is incomplete
    # and identical in size to the old partial the retry budget never moves.
    reset = And(active, 0 < received, received < total)
    verify("a repeated short 200 at equal size has a fixed point",
           And(reset, received == have, failed == 0), rank(received, 0) == rank(have, failed))
    verify("a full-body replacement lowers rank exactly when it adds bytes",
           reset, (rank(received, 0) < rank(have, failed)) == (received > have))
    verify("replacing the partial with a complete response always terminates",
           active, rank(total, 0) < rank(have, failed))
    verify("reporting 200 success on a smaller partial can undo progress",
           And(reset, received < have), rank(received, 0) < rank(have, failed), negative=True)

    # Promotion is abstracted as a successful validation followed by a
    # successful atomic replacement. No property of the digest is assumed.
    validated, renamed = Bool("validated"), Bool("renamed")
    old, new = Ints("old_version new_version")
    installed = If(And(validated, renamed), new, old)
    verify("a failed check or rename preserves the original destination",
           And(old != new, Or(Not(validated), Not(renamed))), installed == old)
    verify("publication requires both validation and replacement",
           old != new, Implies(installed == new, And(validated, renamed)))


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    check()
