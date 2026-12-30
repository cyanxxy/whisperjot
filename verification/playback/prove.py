"""Playback identity, control visibility and asynchronous History actions."""

from z3 import And, Bools, Distinct, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def callbacks():
    # Object identifiers are unique while the two objects coexist.
    first, finish, release, second, deliver, end = Ints("start finish release new deliver end")
    old_id, current_id = Ints("prior_id current_id")
    clocks = And(0 <= first, first < finish, finish <= release, finish < second,
                 second < deliver, deliver < end)
    live_identity = Implies(second < release, old_id != current_id)
    cleared = old_id == current_id
    verify("holding the first instance across allocation excludes stale completion",
           And(clocks, live_identity, second < release), Not(cleared))
    verify("identity after release may clear a newer instance",
           And(clocks, live_identity, release < second), Not(cleared), negative=True)
    # A sequence counter at successful installation is a reference rule.
    g, active, delivered = Ints("generation active delivered")
    valid = And(0 < delivered, delivered <= active, active <= g)
    after = If(active == delivered, 0, active)
    verify("old completion preserves a later playback generation", And(valid, delivered < active),
           after == active)
    verify("current completion releases its generation", And(valid, delivered == active), after == 0)
    verify("clearing an already cleared generation is idempotent", valid,
           If(delivered == after, 0, after) == after)
    old_row, selected_row = Ints("old_row selected_row")
    verify("checking only the selected row cannot distinguish two plays of the same recording",
           And(valid, delivered < active, old_row == selected_row),
           If(old_row == selected_row, 0, active) == after, negative=True)


def controls():
    present, playing, opened, starts, tapped = Bools("present playing opened starts tapped")
    # Visibility at a rendered frame, before the next gesture.
    stop = playing
    old_stop = And(present, playing)
    play = And(present, Not(playing))
    verify("a present file supplies exactly one playback action", present,
           And(Or(stop, play), Not(And(stop, play))))
    verify("file availability is insufficient for stop ownership",
           And(Not(present), playing), old_stop, negative=True)
    next_playing = If(And(tapped, stop), False, If(And(tapped, play), And(opened, starts), playing))
    verify("pressing Stop clears the active state even if the device would refuse a new start",
           And(tapped, playing), Not(next_playing))
    verify("failed play attempt cannot set the active flag",
           And(tapped, play, Or(Not(opened), Not(starts))), Not(next_playing))
    verify("no automatic activation on a missing file", And(Not(present), Not(playing)), Not(next_playing))
    old_next = If(And(tapped, old_stop), False, playing)
    verify("hiding the only action can leave playback active after a tap",
           And(tapped, playing, Not(present)), Not(old_next), negative=True)


def history():
    # An earlier query O is pending. Deletion D removes the row and
    # starts refresh N synchronously. A later old completion is discarded.
    delete, copy, old, fresh = Ints("delete copy older_reply new_reply")
    valid = And(Distinct(delete, copy, old, fresh), delete < fresh)
    old_can_publish = old < delete
    old_wins = And(old_can_publish, old < copy, fresh < old)
    cached = Or(copy < fresh, old_wins)
    verify("an old refresh cannot overwrite the published deletion", valid, Not(old_wins))
    verify("copy after deletion can use the cache only before the new reply",
           And(valid, copy > delete), cached == (copy < fresh))
    verify("cached text can outlast the backing folder",
           And(valid, delete < copy), Not(cached), negative=True)
    verify("a fresh lookup excludes copying after deletion",
           And(valid, delete < copy), Not(And(cached, copy < delete)))

    previous, current, original = Ints("prior_service current_service original_service")
    click, publish, changed = Ints("click publish changed")
    changed_service = And(previous != original, previous != current,
                          changed < click, changed < publish, click != publish)
    shown = If(publish < click, current, previous)
    names_service = shown != original
    verify("published service label agrees with the current destination",
           And(changed_service, publish < click, names_service), shown == current)
    verify("a cached label can name a different service from the retry",
           And(changed_service, names_service, click < publish), shown == current, negative=True)
    verify("label disagreement exactly identifies the pre-publication interval",
           changed_service, And(names_service, shown != current) == (click < publish))


def freshness():
    # Reference policy. Every committed change affecting a row or service
    # advances a revision. A result can only publish for its own revision.
    seen, rev, query, value, displayed, update, snapshot = Ints(
        "seen revision query value displayed update snapshot")
    invariant = And(0 <= seen, seen <= rev, Implies(seen == rev, displayed == value))
    consistent = And(0 <= query, query <= rev, Implies(query == rev, snapshot == value))
    publish = query == rev
    next_seen = If(publish, query, seen)
    next_display = If(publish, snapshot, displayed)
    verify("a new revision immediately disables cached actions", invariant, seen < rev + 1)
    verify("publishing current or discarding stale preserves action freshness",
           And(invariant, consistent),
           And(next_seen <= rev, Implies(next_seen == rev, next_display == value)))
    delayed_seen = If(query == rev + 1, query, seen)
    verify("a held result cannot re-enable cached actions after a commit",
           And(invariant, consistent), delayed_seen < rev + 1)
    verify("a commit without invalidating the display can keep a stale action enabled",
           And(invariant, seen == rev, update != value), Implies(seen == rev, displayed == update), negative=True)


if __name__ == "__main__":
    callbacks()
    controls()
    history()
    freshness()
