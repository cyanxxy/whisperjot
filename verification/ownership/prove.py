"""Ownership, pending work and link order under explicit scheduling assumptions."""

from z3 import And, Bools, Distinct, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def folder():
    # For one root, identity zero denotes a free lock. Each acquisition
    # either fails or atomically replaces zero with the caller identity.
    current, caller, pending, epoch, started = Ints("owner caller pending epoch started")
    valid = And(current >= 0, caller > 0, current != caller)
    acquire = If(current == 0, caller, current)
    verify("an occupied lock excludes a distinct contender", And(valid, current > 0),
           And(acquire == current, acquire != caller))
    verify("a free lock belongs to the first successful caller", And(valid, current == 0),
           acquire == caller)
    release = If(current == caller, 0, current)
    verify("a nonowner cannot release another process's lock", valid, release == current)
    verify("a shared file open admits a second writer", And(valid, current > 0),
           caller == current, negative=True)
    # Work in the earlier process can outlive a handle. The epoch is a
    # specification variable, not stored by the application.
    state = And(pending > 0, started >= 1, epoch >= started, current >= 0)
    authorized = And(current == pending, started == epoch)
    verify("a completed handoff ends earlier write authority", And(state, epoch > started), Not(authorized))
    verify("a released folder has no authorized pending writer", And(state, current == 0), Not(authorized))
    success, disposed, changed, manual = Bools("success disposed text_changed manual")
    # Controls model the old manual-success-only guard. Shutdown now
    # revokes work before handoff, even on failure or automatic recovery.
    publish = Not(And(manual, success, changed))
    late = And(state, disposed, epoch > started, current != pending, current > 0, changed)
    verify("revoked work cannot publish after handoff", late, Not(And(Not(disposed), publish)))
    verify("manual success preserves a successor's changed words", And(late, manual, success), Not(publish))
    verify("automatic completion can publish without an ownership check",
           And(late, Not(manual), success), Implies(publish, authorized), negative=True)
    verify("a late manual timeout with no previous text can publish",
           And(late, manual, Not(success)), Implies(publish, authorized), negative=True)


def launches():
    # Both processes become visible before their check. A deferring copy
    # stays visible until exit. A winner remains present for the whole run.
    a, b, x, y, end_a, end_b = Ints("launchA launchB checkA checkB retireA retireB")
    schedule = And(Distinct(a, b, x, y, end_a, end_b), a < x, x < end_a, b < y, y < end_b)
    # A and B have no incumbent. The first atomic claim is held until exit.
    verify("one Mac owner when both claims are attempted", schedule,
           (If(x < y, 1, 0) + If(y < x, 1, 0)) == 1)
    # Negative control: the previous visible-peer policy.
    # Order the checks by symmetry. A sees B if B has launched. B sees
    # A unless A declined and has already left.
    pair = And(schedule, x < y)
    win_a = x < b
    win_b = And(Not(win_a), end_a < y)
    verify("mutually visible launches cannot both start", pair, Not(And(win_a, win_b)))
    verify("nonoverlapping Mac launches keep the earlier owner", And(pair, x < b), And(win_a, Not(win_b)))
    verify("overlapping launch checks can both defer", pair, Or(win_a, win_b), negative=True)
    # Cold link arrives before the redirected link. Completion of startup
    # delivers the original only after recovery.
    redirect, display, startup = Ints("enqueue display startup")
    order = And(redirect < display, Distinct(redirect, display, startup))
    initial, next_page = Ints("initial redirected")
    # A notification before startup leaves the redirect in the FIFO.
    # The first drain runs after the cold activation on the owner thread.
    drain = If(display < startup, startup + 1, display)
    final = If(startup > drain, initial, next_page)
    verify("an early redirect is applied after the initial link", order, And(drain > startup, final == next_page))
    legacy = If(startup > display, initial, next_page)
    verify("a redirect delivered after startup keeps its requested page",
           And(order, startup < display), final == next_page)
    verify("the older link wins exactly when startup completes last",
           And(order, initial != next_page), (legacy == initial) == (startup > display))
    verify("delivery before startup can reverse the requested order",
           And(order, initial != next_page), legacy == next_page, negative=True)


if __name__ == "__main__":
    folder()
    launches()
