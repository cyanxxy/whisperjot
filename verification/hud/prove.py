"""Exact-arithmetic invariants for the HUD clocks, placement, meter and Undo."""

from z3 import And, Bools, If, Implies, Ints, Not, Or, Real, Reals, ToInt

from verification.audio.prove import verify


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
    animated, level, hint, tick = Bools("animated level hint tick")
    # OnCoordinatorChanged also draws when a hint changes, even with no meter.
    redraw = Or(hint, And(animated, tick), And(Not(animated), level))
    shown = If(redraw, elapsed, old)
    verify("animated timer catches a missing level on its next frame",
           And(valid, animated, tick, Not(level)), shown == elapsed)
    verify("unchanged reduced-motion display misses a second boundary",
           And(valid, Not(animated), Not(level), Not(hint), now - last == 1_100_000),
           shown == elapsed, negative=True)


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


if __name__ == "__main__":
    display_time()
    placement()
    meter()
    undo()
