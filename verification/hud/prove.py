"""HUD clocks, placement, meter, Undo and deferred warning invariants."""

from z3 import And, Bools, If, Implies, Int, Ints, Not, Or, Real, Reals, ToInt

from verification.audio.prove import verify
from verification.hud.controls import PROCESSING, enumerate_edges
from verification.hud.notices import graph


def display_time():
    # Duration in integer microseconds. The displayed value is truncated
    # to seconds, split into minutes and a two-digit seconds field.
    start, last, now, step = Ints("start last now step")
    valid = And(start >= 0, start <= last, last <= now)
    elapsed = (now - start) / 1_000_000
    old = (last - start) / 1_000_000
    verify("timer decomposition preserves every whole second", valid,
           And(elapsed == 60 * (elapsed / 60) + elapsed % 60, elapsed % 60 >= 0, elapsed % 60 < 60))
    verify("steady-clock display never runs backward", valid, elapsed >= old)
    verify("subsecond refresh gaps lose at most one displayed second",
           And(valid, now - last < 1_000_000), elapsed <= old + 1)
    verify("the first held timer digit appears at ten seconds", valid,
           (now - start >= 10_000_000) == (elapsed >= 10))
    verify("keeping the origin at lock preserves the elapsed duration",
           And(valid, last - start >= 1_000_000),
           (now - last) / 1_000_000 < elapsed)
    verify("backward wall adjustment can produce a negative duration",
           And(valid, now - start == 30_000_000, step == -60_000_000),
           now + step - start >= 0, negative=True)
    # ContinuousClock has its own arbitrary epoch. Duration.components
    # splits whole seconds from the residual fraction before formatting.
    epoch, seconds, fraction = Ints("epoch seconds fraction")
    delta = (now + epoch) - (start + epoch)
    split = And(valid, delta == seconds * 1_000_000 + fraction, fraction >= 0, fraction < 1_000_000)
    verify("continuous duration components give the displayed seconds at any epoch",
           split, seconds == elapsed)
    verify("cancel cue uses the full duration even inside second zero", split,
           (delta > 500_000) == Or(seconds > 0, fraction > 500_000))
    verify("a wall-clock step can turn an accidental tap into an audible cancel",
           And(valid, now - start <= 500_000, step > 0), now + step - start <= 500_000,
           negative=True)
    # The Windows clock schedules one tick at the next second boundary.
    wait = 1_000_000 - (last - start) % 1_000_000
    verify("one-shot timer targets exactly the next second", valid,
           And(wait > 0, wait <= 1_000_000, last + wait - start == (old + 1) * 1_000_000))
    animated, level, hint, tick = Bools("animated level hint tick")
    shown = If(Or(hint, tick), elapsed, old)
    verify("a clock tick refreshes without motion or levels",
           And(valid, tick, Not(level), Not(hint)), shown == elapsed)
    # Negative control: the old display relied on animation frames or levels.
    previous = If(Or(hint, And(animated, tick), And(Not(animated), level)), elapsed, old)
    verify("animated timer catches a missing level on its next frame",
           And(valid, animated, tick, Not(level)), previous == elapsed)
    verify("unchanged reduced-motion display misses a second boundary",
           And(valid, Not(animated), Not(level), Not(hint), now - last == 1_100_000),
           previous == elapsed, negative=True)


def processing():
    # Project every reachable transition onto the two display decisions.
    # Count callbacks independently, resetting the count on exit. This
    # checks the visible status even if Frame.slow and display() disagree.
    paths, edges, _ = enumerate_edges()
    enabled = {a for a, trace, _ in edges if trace[-1] == "S"}
    busy, old, available = Bools("busy old available")
    states = Or(*[And(busy == (a.session in PROCESSING), old == (a.display() == "slow"),
                      available == (a in enabled)) for a in paths])
    verify("every processing layout permits the timer exactly until first display",
           states, available == And(busy, Not(old)))
    rows = {(a.display() == "slow", b.display() == "slow", b.session in PROCESSING,
             trace[-1] == "S", b.preview != "empty", trace[-1] in "VKE")
            for a, trace, b in edges}
    new, fired, preview, edit = Bools("new fired preview edit")
    relation = Or(*[And(old == a, new == b, busy == c, fired == d, preview == e, edit == f)
                    for a, b, c, d, e, f in rows])
    # At rest the count and the visible bit both start at zero.
    count = Int("count")
    step = And(relation, count == If(old, 1, 0))
    updated = If(busy, count + If(fired, 1, 0), 0)
    verify("at most one slow callback per processing run and none hidden",
           step, updated == If(new, 1, 0))
    verify("changing or clearing a preview preserves the processing status",
           And(relation, edit), And(busy, old == new))
    verify("advancing processing cannot hide a delivered slow status",
           And(relation, old, busy, Not(edit)), new)
    verify("leaving processing clears the slow status",
           And(relation, old, Not(busy)), Not(new))
    verify("a compact-only status loses a slow callback behind a preview",
           And(step, preview, fired), updated == If(And(new, Not(preview)), 1, 0), negative=True)
    verify("restarting the timer on a stage change breaks the display invariant",
           And(step, old, busy, Not(edit)), updated == 0, negative=True)


def correction_hold():
    # Exact microseconds on the continuous clock. A later dismissal may
    # be delayed arbitrarily. No new correction supersedes this one.
    start, hold, done, dismiss, step = Ints("start hold done dismiss step")
    valid = And(hold >= 0, done >= start)
    deadline = start + hold
    delay = If(done < deadline, deadline - done, 0)
    result = done + delay
    verify("a correction defers the result by at most its original hold",
           valid, And(delay >= 0, delay <= hold, result == If(done >= deadline, done, deadline)))
    verify("an empty preview is ignored exactly while the result must wait",
           valid, (done < deadline) == (delay > 0))
    verify("the hold cannot block a pending warning at result dismissal",
           And(valid, dismiss >= result), dismiss >= deadline)
    verify("a backward wall step before completion can extend the whole hold",
           And(valid, step < 0, done < deadline), deadline - (done + step) <= hold, negative=True)
    verify("a backward wall step after completion can strand a pending warning",
           And(valid, step < 0, dismiss > result), dismiss + step >= deadline, negative=True)


def placement():
    # The window is guaranteed to fit only when the scaled area
    # accommodates the whole pill and its bottom margin.
    x, y, w, h, width, height, margin = Ints("x y w h width height margin")
    fits = And(width > 0, height > 0, margin >= 0, w >= width, h >= height + margin)
    left = x + (w - width) / 2
    top = y + h - height - margin
    verify("overlay stays inside its work area", fits,
           And(left >= x, left + width <= x + w, top >= y, top + height <= y + h))
    error = (2 * x + w) - (2 * left + width)
    verify("horizontal centering has at most half a pixel of bias", fits, Or(error == 0, error == 1))
    verify("bottom offset independent of screen origin", fits, top + height + margin == y + h)
    verify("ignoring a negative display origin can move the pill off screen",
           And(fits, x < 0, w <= -x), (w - width) / 2 < x + w, negative=True)
    scaled = Real("scaled")
    rounded = -ToInt(-scaled)
    verify("ceiling to physical pixels never shrinks the requested width", scaled > 0,
           And(rounded >= scaled, rounded < scaled + 1))
    primary, baseline, box_height = Reals("primary baseline box_height")
    # A Cocoa window with lower edge baseline has its screen-space top
    # at primary - baseline - box_height.
    upper = primary - baseline - box_height
    verify("flipping a global window midpoint preserves the Cocoa center",
           And(primary > 0, box_height > 0), primary - (upper + box_height / 2) == baseline + box_height / 2)


def meter():
    # Both elapsed-time smoothers supply gain = 1 - (1 - alpha)^frames.
    # Treat a finite gain in [0,1] as a premise, independently of libm.
    previous, target, gain, glow = Reals("previous target gain glow")
    bounds = And(0 <= previous, previous <= 1, 0 <= target, target <= 1, 0 <= gain, gain <= 1)
    updated = previous + (target - previous) * gain
    verify("meter smoothing preserves the unit interval", bounds, And(0 <= updated, updated <= 1))
    verify("meter smoothing never overshoots a target", bounds,
           And(Implies(previous <= target, updated <= target), Implies(target <= previous, target <= updated)))
    verify("repeated timestamp leaves the meter unchanged", And(bounds, gain == 0), previous == updated)
    raw = 6 + 32 * updated + glow
    bar = If(raw < 6, 6, If(raw > 38, 38, raw))
    verify("listening clamp bounds the bar and changes it by at most two points",
           And(bounds, -2 <= glow, glow <= 2),
           And(6 <= bar, bar <= 38, raw - 2 <= bar, bar <= raw + 2))
    verify("a gain above one permits overshoot", And(0 <= target, target <= 1, previous == 0, gain > 1),
           updated <= 1, negative=True)


def undo():
    # One notice per unique entry. The coordinator removes a new entry
    # or undoes one or both fields on an existing entry.
    n, inserted, casing, spelling, both = Ints("n inserted casing spelling both")
    valid = And(inserted >= 0, casing >= 0, spelling >= 0, both >= 0,
                n == inserted + casing + spelling + both, n > 0)
    actions = inserted + casing + spelling + 2 * both
    verify("merged Undo affects between one and two fields or entries per word", valid,
           And(n <= actions, actions <= 2 * n))
    verify("one removal and no field changes require a one-entry new batch", valid,
           And(inserted == 1, actions == 1) == And(n == 1, inserted == 1))
    verify("an existing learned entry can survive Undo", And(valid, n == 1, casing == 1),
           inserted == 1, negative=True)
    # The label names the headline and counts other IDs, even when an
    # existing ID has two field edits or is included in both batches.
    other, shared = Ints("other shared")
    merge = And(valid, other > 0, shared >= 0, shared <= n, shared <= other)
    more = (n - 1) + (other - shared)
    verify("a merged Undo names one term only for two matching singleton batches",
           merge, (more == 0) == And(n == 1, other == 1, shared == 1))
    verify("Undo label counts the union of affected IDs, including edits to both fields",
           And(merge, more > 0), more + 1 == actions - both + other - shared)
    verify("counting operations instead of IDs overstates a two-field Undo",
           And(valid, both > 0), actions == n, negative=True)


def notices():
    # Project each reachable edge onto one arbitrarily chosen warning.
    # Position zero means absent, position one is next to display.
    positions = set()
    for before, trace, after in graph():
        event = trace[-1]
        for reason in "MG":
            opportunity = event in "CD"
            positions.add((before.warnings.find(reason) + 1, after.warnings.find(reason) + 1,
                           event.upper() == reason, opportunity, opportunity and after.visible == reason))

    def edge(old, new, offered, ready, shown):
        return Or(*[And(old == a, new == b, offered == int(c), ready == int(d), shown == int(e))
                    for a, b, c, d, e in sorted(positions)])

    old, new, offered, ready, shown = Ints("old new offered ready shown")
    relation = edge(old, new, offered, ready, shown)
    # Ghost counters count distinct admissions, not repeated offers while
    # already pending. Both start at zero with the empty queue.
    admitted, displayed = Ints("admitted displayed")
    owed = If(old > 0, 1, 0)
    admit = If(And(offered == 1, old == 0), 1, 0)
    balance = admitted - displayed + admit - shown
    induction = And(relation, displayed >= 0, admitted - displayed == owed)
    verify("HUD warning balance is initially zero", And(old == 0, admitted == 0, displayed == 0),
           admitted - displayed == owed)
    verify("each accepted warning is either displayed once or still pending",
           induction, balance == If(new > 0, 1, 0))
    verify("both warning kinds fit in two queue positions", relation,
           And(old >= 0, old <= 2, new >= 0, new <= 2))
    verify("new offers and intervening recordings never move a warning back",
           And(relation, old > 0, ready == 0), And(new == old, shown == 0))
    verify("each eligible dismissal or cancel advances the oldest warning first",
           And(relation, old > 0, ready == 1), And(new == old - 1, (shown == 1) == (old == 1)))
    # With no deadline on the next eligible dismissal, the bound is on
    # opportunities, not seconds. Intervening steps preserve the rank.
    final, offered_again, shown_again = Ints("final offered_again shown_again")
    verify("two display opportunities suffice despite intervening offers",
           And(relation, old > 0, ready == 1, edge(new, final, offered_again, 1, shown_again)),
           And(shown + shown_again == 1, final == 0))
    verify("dropping a waiting warning on an unrelated offer breaks balance",
           And(induction, old > 0, ready == 0, offered == 0), balance == 0, negative=True)
    verify("letting a learned toast bypass a warning breaks progress",
           And(relation, old == 2, ready == 1), If(ready == 1, old, new) < old, negative=True)
    verify("counting a duplicate offer as a second admission breaks balance",
           And(induction, old > 0, offered == 1), admitted + 1 - displayed == If(new > 0, 1, 0),
           negative=True)


if __name__ == "__main__":
    display_time()
    processing()
    correction_hold()
    placement()
    meter()
    undo()
    notices()
