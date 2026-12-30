"""Last-result consistency, manual paste delivery and History search."""

from z3 import And, Bools, Distinct, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def snapshot():
    # Abstract distinct texts by positive integers. Zero means no entry.
    original, edited, last_id, row_id = Ints("original edited last_id row_id")
    update, delete, clear, inside = Bools("replace remove clear_all before_finish")
    legal = And(original > 0, edited > 0, original != edited, last_id > 0, row_id > 0,
                If(update, 1, 0) + If(delete, 1, 0) + If(clear, 1, 0) <= 1)
    target = row_id == last_id
    stored = If(And(clear, Not(inside)), 0,
                If(And(target, delete), 0, If(And(target, update), edited, original)))
    # Mac retains an identity and resolves the folder again on demand.
    # This model assumes successful reads, writes and no ID reuse.
    forgotten = Or(And(clear, Not(inside)), And(inside, target, delete))
    exists = Not(And(target, delete))
    current = If(And(target, update), edited, original)
    resolved = If(Or(forgotten, Not(exists)), 0, current)
    verify("Mac Paste Last resolves the current row or no text", legal, resolved == stored)
    # The old string cache is still the Windows Core behavior.
    readback = If(And(target, delete), 0, If(And(target, update), edited, original))
    cache = If(inside, readback, If(clear, 0, original))
    verify("active-session readback reflects changes before insertion finishes",
           And(legal, inside), cache == stored)
    verify("changes to an unrelated row leave the last result alone",
           And(legal, Not(target), Not(clear)), And(cache == original, stored == original))
    verify("Delete All after insertion clears the buffer", And(legal, clear, Not(inside)),
           And(stored == 0, cache == 0))
    verify("only a later change to this transcript can desynchronize the snapshot", legal,
           (stored != cache) == And(Not(inside), target, Or(delete, update)))
    verify("a deleted result can remain available", And(legal, target, delete, Not(inside)), cache == stored,
           negative=True)
    verify("an edited result can retain old wording", And(legal, target, update, Not(inside)), cache == stored,
           negative=True)


def delivery():
    secure, during, permission, posted, read, focused, enabled, manual = Bools(
        "initial_block second_block allowed post read focus setting manual")
    # AX outcomes: landed, secure field, panel, unknown focus, unavailable.
    ax, = Ints("ax")
    valid = And(ax >= 0, ax <= 4)
    keyboard_path = And(Not(secure), ax >= 2, Not(during))
    post = And(keyboard_path, permission)
    submit = And(Not(manual), enabled, focused, Not(secure),
                 Or(ax == 0, And(ax != 2, post, posted, read)))
    verify("automatic Return is excluded on every manual path", And(valid, manual), Not(submit))
    verify("direct insertion never also posts a paste", And(valid, ax == 0), Not(post))
    verify("a block at either clipboard checkpoint prevents posting",
           And(valid, Or(secure, ax == 1, during)), Not(post))
    verify("a reported panel handoff disables Return", And(valid, ax == 2), Not(submit))
    verify("a manual action treated as automatic could post Return",
           And(valid, enabled, focused, Not(secure), Not(manual)), Not(submit), negative=True)


def search():
    # K is the next keystroke. T starts its refresh, B publishes its result,
    # and R is the previous refresh returning. The query strings differ.
    k, t, b, r = Ints("keystroke timer latest older")
    order = And(k < t, t < b, Distinct(k, t, b, r))
    generation = 1 + If(t < r, 1, 0)
    publish = generation == 1
    verify("a new refresh prevents the older read from publishing", And(order, t < r), Not(publish))
    verify("the stale publication window ends at the next timer", order,
           And(k < r, publish) == And(k < r, r < t))
    verify("a keystroke alone does not supersede a pending read", And(order, k < r), Not(publish), negative=True)
    # Each input character is either normal or one of the three escaped
    # SQL LIKE symbols. Already emitted escapes are never visited again.
    char, = Ints("character")
    valid = And(char > 0, char <= 0x10ffff)
    special = Or(char == 92, char == 37, char == 95)
    lead = If(special, 92, char)
    literal = If(lead == 92, char, lead)
    verify("the encoded character cannot start an unescaped wildcard", valid, And(lead != 37, lead != 95))
    verify("one literal LIKE symbol survives unescaping", valid, literal == char)
    verify("omitting underscore escaping introduces a wildcard", valid,
           If(Or(char == 92, char == 37), 92, char) != 95, negative=True)


if __name__ == "__main__":
    snapshot()
    delivery()
    search()
