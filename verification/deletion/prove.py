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


def discard():
    # One discarded recording and one relaunch. A truncated permit alone
    # looks like an interrupted Esc and is retained for manual recovery.
    move, marker, revoke = Bools("move marker revoke")
    pending = And(Not(move), Not(marker))
    send = And(pending, Not(revoke))
    verify("any successful protection prevents recovery of discarded audio",
           Or(move, marker, revoke), Not(send))
    verify("a moved or marked discard never appears as a long cancellation",
           Or(move, marker), Not(pending))
    verify("simultaneously refused move, marker and revocation admit recovery",
           And(Not(move), Not(marker), Not(revoke)), Not(send), negative=True)

    # An arbitrary ID from the union of the initial and current rows.
    selected, exists, file_ok, index_ok, id_ok, folder_ok, live, moved = Bools(
        "confirmed exists file_unchanged index_unchanged id_match folder_match active moved")
    file_words, index_words = Bools("file_words index_words")
    eligible = And(exists, id_ok, folder_ok, Not(live), file_ok, index_ok, Not(file_words), Not(index_words))
    deleted = And(selected, eligible, moved)
    verify("discarded rows belong to both the confirmed and current selection",
           deleted, And(selected, eligible))
    verify("a transcript in either store prevents bulk discard",
           Or(file_words, index_words), Not(deleted))
    verify("a selection computed on confirmation can include a new arrival",
           And(Not(selected), eligible, moved), Not(And(eligible, moved)), negative=True)
    verify("checking only frozen IDs can destroy a newly recovered recording",
           And(selected, moved, exists, file_words), Not(And(selected, moved)), negative=True)


def launch_cleanup():
    # One previous crash cut. A moved folder must have an owned UUID name.
    # The other route requires a readable discard marker and a successful move.
    in_removed, uuid, marked, moved, safe, erased, indexed = Bools(
        "in_removed uuid marked moved real_directory erased index_open")
    identifiable = If(in_removed, uuid, And(marked, moved))
    recovery_scan = And(indexed, safe, identifiable, erased)
    maintenance = And(Not(indexed), safe, identifiable, erased)
    cleaned = Or(recovery_scan, maintenance)
    verify("an absent index cannot prevent cleanup of a known discard",
           And(Not(indexed), safe, identifiable, erased), cleaned)
    verify("a redirected removal directory never grants deletion",
           Not(safe), Not(cleaned))
    verify("unmarked recordings survive cleanup regardless of index availability",
           And(Not(in_removed), Not(marked)), Not(cleaned))
    verify("relying on a recovery scan alone can retain a moved discard",
           And(in_removed, uuid, safe, erased, Not(indexed)), recovery_scan == cleaned, negative=True)
    verify("following a redirected directory can erase a matching name",
           And(in_removed, uuid, Not(safe), erased), And(identifiable, erased) == cleaned, negative=True)


def confirmation():
    shown, first, current = Ints("shown first_reply second_reply")
    raw_match, revision_match, same_id, readable, writable = Bools(
        "raw_match revision_match same_id readable writable")
    allowed = And(same_id, readable, writable, raw_match, revision_match)
    commit = And(allowed, current == first)
    verify("a confirmed replacement must still match when saving",
           And(commit, first != shown), And(current == first, raw_match, revision_match))
    verify("a second reply invalidates confirmation of the first",
           And(allowed, first != shown, current != first), Not(commit))
    verify("trusting a prior conflict answer can overwrite a second reply",
           And(allowed, first != shown, current != first), Not(allowed), negative=True)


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
    discard()
    launch_cleanup()
    confirmation()
    edits()
    editor()
