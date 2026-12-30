"""Integer bounds on WASAPI retries, stop, and startup notification order."""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def retries():
    # State before the next reopen call. A completed rebuild consumes
    # a group of four possible opens even when its first attempt worked.
    groups, used, calls, waited = Ints("groups used calls waited")

    def delay(n):
        return If(n == 0, 0, If(n == 1, 150, If(n == 2, 550, 1550)))

    def rank(g, u):
        return (3 - g) * 4 - u

    def valid(g, u, c, t):
        return And(0 <= g, g < 3, 0 <= u, u < 4,
                   1 + g + u <= c, c <= 1 + 4 * g + u,
                   delay(u) <= t, t <= 1550 * g + delay(u))

    now = valid(groups, used, calls, waited)
    verify("first loss enters the first recovery group", And(groups == 0, used == 0, calls == 1, waited == 0), now)
    verify("at most 13 opens and 4650 ms scheduled backoff", now,
           And(calls + 1 <= 13, waited <= 4650, rank(groups, used) > 0))
    next_wait = waited + If(used == 0, 150, If(used == 1, 400, 1000))
    verify("failed open consumes one attempt and observes the next delay", And(now, used < 3),
           And(valid(groups, used + 1, calls + 1, next_wait),
               rank(groups, used + 1) == rank(groups, used) - 1))
    verify("another device loss after recovery strictly reduces the budget", And(now, groups < 2),
           And(valid(groups + 1, 0, calls + 1, waited),
               rank(groups + 1, 0) < rank(groups, used)))
    verify("clearing the rebuild count can defeat progress", And(now, groups > 0),
           rank(0, 0) < rank(groups, used), negative=True)
    verify("a fourth group would exceed the open limit", And(now, groups == 2, used == 3, calls == 12),
           calls + 2 <= 13, negative=True)


def events():
    # Compare owner publication positions. The two callbacks may come
    # from different contexts. No manual release or cancellation here.
    startup, death, refusal = Ints("startup death refusal")
    valid = And(startup >= 0, death >= 0, refusal >= 0, startup != death,
                startup != refusal, death != refusal)
    first, last = If(death < refusal, death, refusal), If(death < refusal, refusal, death)
    stop_on_death = And(death > startup, Not(And(startup < refusal, refusal < death)))
    stop_on_refusal = And(refusal > startup, Not(And(startup < death, death < refusal)))
    stops = If(stop_on_death, 1, 0) + If(stop_on_refusal, 1, 0)
    verify("the old recording-only handler requires a notice after startup", valid,
           And(stops <= 1, (stops == 1) == (startup < last)))
    verify("two early notices can both be lost", valid, stops == 1, negative=True)
    owner_stops = If(death < refusal, 1, 0) + If(refusal < death, 1, 0)
    verify("the first failure stops the owned capture during warming or recording",
           valid, And(owner_stops == 1, Or(first < startup, first > startup)))

    armed, seen, now = Ints("armed seen now")
    has_frames, stopping = Bools("has_frames stopping")
    time = And(0 <= armed, armed <= seen, seen <= now)
    stalled = And(Not(stopping), now - If(has_frames, now, seen) >= 2000)
    verify("a packet at the stall boundary resets the clock", And(time, now - seen == 2000, has_frames),
           Not(stalled))
    verify("empty waits stall at two seconds unless already draining", And(time, Not(has_frames)),
           stalled == And(Not(stopping), now >= seen + 2000))


def drain():
    # Compare the linearization of successful channel writes with closure.
    # stop waits only for the capture side, then closes and drains the writer.
    announced, n, close, offered, prefix = Ints("announced n close offered prefix")
    valid = And(announced >= 0, n > 0, announced < close, announced < offered,
                close != offered, prefix >= 0)
    written = prefix + If(offered < close, n, 0)
    verify("the drain includes the last admitted packet", And(valid, offered < close),
           written == prefix + n)
    verify("an announced late packet creates an exact frame deficit", And(valid, close < offered),
           prefix + n - written == n)
    verify("device availability alone cannot guarantee a complete drain", valid,
           written == prefix + n, negative=True)
    started, stop, returned, open_at = Ints("started stop returned open_at")
    # Timeout witnesses ignore scheduling and writer delay. That gives
    # a possible schedule, not an upper bound on wall time.
    late = And(started == 0, stop == started + 5000, returned == stop + 3000, open_at > returned)
    verify("a late open can follow both deadlines", late, open_at <= returned, negative=True)
    check_at, activated = Ints("check_at activated")
    verify("a pre-open stop check still admits later completion across the deadline",
           And(started == 0, started <= check_at, check_at < stop, stop == 5000,
               returned == stop + 3000, activated >= check_at), activated <= returned, negative=True)
    verify("an abandoned opening cannot publish success or enter the pump",
           And(started == 0, started <= check_at, check_at <= activated, stop > started, stop <= activated),
           Not(And(check_at < stop, activated < stop)))


if __name__ == "__main__":
    retries()
    events()
    drain()
