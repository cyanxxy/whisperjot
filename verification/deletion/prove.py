"""One session folder, one in-flight request and serial user operations.

The folder model cuts between operations, not inside a database transaction.
Text equality and identity of accepted save events are distinct relations.
"""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def deletion():
    exists, spared, can_move, indexed, success = Bools("exists spared can_move indexed success")
    moved = And(exists, Not(spared), can_move)
    in_tree = And(exists, Not(moved))
    # Reindex reads the canonical tree, never the temporary removal area.
    # An interrupted operation can leave the old row in the index.
    row_after_restart = If(in_tree, True, False)
    verify("moving the folder excludes its row on reindex", moved, Not(row_after_restart))
    verify("an interrupted sweep retains the active folder", And(exists, spared), And(in_tree, Not(moved)))
    verify("a refused move keeps the recoverable folder", And(exists, Not(can_move)), in_tree)
    verify("index-only deletion can be undone by restarting",
           And(exists, Not(can_move), Not(indexed)), Not(row_after_restart), negative=True)
    # After a completed deletion, publication checks the folder again.
    publish = And(success, in_tree)
    verify("a completed delete blocks successful publication", And(moved, success), Not(publish))
    verify("even a stale index cannot authorize publication after a move",
           And(moved, indexed, success), Not(And(indexed, publish)))
    verify("using a cached row to authorize publication can restore a ghost",
           And(moved, success, indexed), Not(And(indexed, success)), negative=True)


def edits():
    old, first, last, version, writes = Ints("start first latest version writes")
    # Distinct text values are abstract integers. A successful edit changes
    # the current value and increments a specification-only revision.
    valid = And(version >= 0, writes >= 0, Implies(writes == 0, old == last),
                Implies(writes == 1, old != last))
    changed = last != old
    newer = version + writes > version
    verify("a different final value implies a newer edit", valid, Implies(changed, newer))
    verify("text comparison detects zero or one intervening save", And(valid, writes <= 1), changed == newer)
    verify("a second save can restore the old text without restoring its age",
           And(valid, writes == 2, first != old, last != first), changed == newer, negative=True)
    full, present, keep = Bools("complete folder keep_audio")
    publish = And(present, full, Not(changed))
    purge = And(publish, Not(keep))
    verify("a distinct edit protects stored audio from retry purge", And(valid, changed), Not(purge))
    verify("an absent folder is never eligible for a retry write", And(valid, Not(present)), Not(publish))
    verify("a revision guard protects arbitrarily many accepted edits", And(valid, writes > 0),
           Not(And(full, present, version + writes == version)))
    verify("text comparison can purge audio despite a newer save",
           And(valid, writes == 2, first != old, last != first, full, present, Not(keep)),
           Not(purge), negative=True)


def editor():
    # The Windows dialog observes the record at open, checks it when the
    # user presses Save and then schedules a separate write.
    original, checked, current, draft = Ints("original checked current draft")
    accept, alive = Bools("confirm alive")
    edit = And(draft != original, draft != checked)
    prompt = checked != original
    write = And(alive, edit, Or(Not(prompt), accept))
    verify("an observed conflicting retry requires acceptance", And(edit, prompt, Not(accept)), Not(write))
    verify("an unchanged snapshot makes the dialog check sufficient", And(edit, current == checked),
           Implies(And(write, current != original), And(prompt, accept)))
    verify("a retry in the worker gap can bypass confirmation",
           And(edit, alive, current != draft, current != original, Not(accept)),
           Implies(write, prompt), negative=True)
    # In the Mac sheet the optimistic value wins over an unchanged record
    # until another record notification or until the detail sheet closes.
    saved, refreshed = Bools("saved refreshed")
    stored = If(saved, draft, original)
    shown = If(refreshed, stored, draft)
    verify("a successful correction agrees with the optimistic display", And(edit, saved), shown == stored)
    verify("a rejected correction without refresh can leave stale display text",
           And(edit, Not(saved), Not(refreshed)), shown == stored, negative=True)


if __name__ == "__main__":
    deletion()
    edits()
    editor()
