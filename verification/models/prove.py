"""Model-file progress, GGUF descriptor bounds and two-file publication.

The copy model starts with a fixed source, whole writes and integer byte
counts. Model identities are opaque labels. No inference is performed.
"""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import minimum, verify

CHUNK = 1 << 20
HEADER = 64 << 20


def copying():
    size, have, read, last = Ints("size copied read last")
    step = And(size > 0, have >= 0, have < size, read > 0, read <= CHUNK, read <= size - have)
    after = have + read
    verify("a successful copy advances within the fixed source", step, And(have < after, after <= size))
    verify("remaining bytes decrease on every nonempty copy", step, And(0 <= size - after, size - after < size - have))
    verify("a prior byte is outside the next write", And(step, last >= 0, last < have), last < after - read)
    verify("a newly copied offset has a unique in-block index",
           And(step, have <= last, last < after), And(0 <= last - have, last - have < read))
    verify("a full-buffer stride on a short read leaves a gap", And(step, read < CHUNK), have + CHUNK == after, negative=True)


def headers():
    n, width, consumed, field, size = Ints("elements width consumed field length")
    widths = Or(width == 1, width == 2, width == 4, width == 8)
    array = And(n >= 0, n <= 1 << 20, widths)
    verify("fixed-width GGUF arrays fit both skip counters", array, And(n * width >= 0, n * width <= 8 << 20))
    bounds = And(consumed >= 0, consumed <= HEADER, field >= 0, field <= 8 << 20)
    verify("a bounded header read has representable end", bounds, consumed + field < 2 ** 31)
    room = HEADER - consumed
    verify("the cumulative guard rejects exactly the reads that exceed remaining room", bounds,
           (consumed + field > HEADER) == (field > room))
    metadata, name, dims = Ints("metadata name dimensions")
    # GGUF header layout from transcribe.cpp af4ea6d, ggml/include/gguf.h,
    # checked 2026-12-26. One declared tensor follows the metadata.
    desc = 8 + name + 4 + dims * 8 + 4 + 8
    partial = And(metadata >= 24, 1 <= name, name <= 65536, 1 <= dims, dims <= 8,
                  metadata <= size, size < metadata + desc)
    verify("the declared descriptor adds 32 through 65624 bytes", partial,
           And(desc >= 32, desc <= 65624))
    verify("finishing metadata alone cannot establish descriptor completeness", partial,
           Implies(size >= metadata, size >= metadata + desc), negative=True)
    offset = ((metadata + desc + 31) / 32) * 32
    verify("the default payload alignment starts beyond the descriptor", partial,
           And(offset >= metadata + desc, offset - metadata - desc < 32, offset % 32 == 0))


def publish():
    present, same_size, same_content, complete, write_ok, existing = Bools(
        "present same_size same_content copied manifest_ok previous_manifest")
    valid = And(Implies(same_content, same_size), Implies(same_size, present), Implies(existing, present))
    # Complete means staged, verified and admitted for publication. A failed
    # manifest rename rolls back a new placement, never a pre-existing copy.
    move = And(complete, Not(same_content))
    published = And(complete, write_ok)
    file = Or(present, And(move, write_ok))
    correct = If(move, file, same_content)
    verify("a successful serial manifest publication has a file", And(valid, published), file)
    verify("a copy stopped before placement preserves the previous file",
           And(valid, Not(complete)), And(file == present, correct == same_content, Not(published)))
    verify("a different length is repaired on successful reimport",
           And(valid, published, Not(same_size)), correct)
    verify("same-length damage is repaired on successful reimport", And(valid, published, same_size), correct)
    verify("a refused first manifest leaves no model", And(valid, Not(present), Not(write_ok)), Not(file))
    verify("an interrupted staged manifest preserves an existing entry", And(valid, existing, Not(write_ok)),
           And(Or(existing, published), file))
    old_move = And(complete, Not(same_size))
    verify("matching length alone cannot establish matching contents", And(valid, published, same_size),
           If(old_move, True, same_content), negative=True)
    verify("refusing the final manifest without rollback can leave new bytes behind",
           And(valid, Not(present), complete, Not(write_ok)), Not(Or(present, old_move)), negative=True)
    # If the existing manifest is truncated before a failed replacement,
    # the next scan cannot reconstruct the old model from the bytes alone.
    truncated, = Bools("truncated")
    readable = Or(published, And(existing, Not(truncated)))
    verify("an interrupted in-place manifest rewrite can hide a prior entry",
           And(valid, existing, complete, truncated, Not(write_ok)), And(readable, file), negative=True)
    verify("a failure before opening an existing manifest preserves visibility",
           And(valid, existing, Not(truncated), Not(write_ok)), And(readable, file))


def selection():
    # An explicit ID is resolved only by equality. Compare the candidate at
    # a possible hit with the requested ID, without assuming display names
    # distinguish models. The cache also checks the current display name.
    selected, candidate, label, previous = Ints("selected candidate label previous")
    # Zero is the empty result. Induct over the ordered catalog followed
    # by the imported rows, carrying the first matching ID forward.
    prior, = Ints("found")
    match = selected == candidate
    step = And(selected > 0, candidate > 0, Or(prior == 0, prior == selected))
    result = If(prior != 0, prior, If(match, candidate, 0))
    verify("explicit selection never substitutes another ID", step,
           Or(result == 0, result == selected))
    verify("an absent choice is not replaced by a namesake",
           And(step, prior == 0, Not(match), label == previous), result == 0)
    verify("the first matching ID stays selected", And(step, Or(prior != 0, match)), result == selected)
    shown = If(And(match, previous == label), previous, label)
    verify("renamed rows reflect the latest manifest", step, shown == label)
    cached_label = If(match, previous, label)
    verify("reusing a row by ID need not refresh its name",
           And(step, match, label != previous), cached_label == label, negative=True)
    length, = Ints("elements")
    take = minimum(length, 64)
    verify("display name truncation preserves a nonempty prefix of up to 64 elements",
           length > 0, And(take >= 1, take <= length, take <= 64, Implies(length <= 64, take == length)))


if __name__ == "__main__":
    copying()
    headers()
    publish()
    selection()
