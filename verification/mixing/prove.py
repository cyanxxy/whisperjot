"""Exact-arithmetic reference for the microphone path. See README for the native bounds."""

from z3 import And, BitVec, Bools, If, Implies, Ints, Not, Or, Reals

from verification.audio.prove import verify


def layout():
    frames, width, i, j, c, d = Ints("frames width i j c d")
    valid = And(frames > 0, width >= 2, 0 <= i, i < frames, 0 <= c, c < width)
    pair = And(valid, 0 <= j, j < frames, 0 <= d, d < width)
    verify("interleaved address lies in the packet", valid, i * width + c < frames * width)
    verify("interleaved addresses distinguish frames and lanes", pair,
           (i * width + c == j * width + d) == And(i == j, c == d))
    verify("planar sample offset fits its channel", valid,
           And(c * frames <= c * frames + i, c * frames + i < (c + 1) * frames))
    verify("unit stride aliases interleaved lanes", And(pair, i != j),
           i + c != j + d, negative=True)


def mixing():
    x, peak, rms, sample, total, n = Reals("lane peak rms sample sum n")
    levels = And(0 <= x, x <= peak, peak <= 1)
    verify("audible power rule matches RMS gate", levels,
           (100 * x * x >= peak * peak) == (10 * x >= peak))
    verify("loudest channel survives including silence", And(levels, x == peak),
           10 * x >= peak)
    verify("averaging accumulator base", And(total == 0, n == 0), And(-n <= total, total <= n))
    verify("averaging accumulator step",
           And(n >= 0, -n <= total, total <= n, -1 <= sample, sample <= 1),
           And(-(n + 1) <= total + sample, total + sample <= n + 1))
    verify("averaging cannot amplify beyond full scale", And(n >= 1, -n <= total, total <= n),
           And(-1 <= total / n, total / n <= 1))
    valid = And(levels, 0 <= rms, rms <= 1)
    out = If(2 * rms < peak, peak, rms)
    verify("cancellation rule matches power oracle", valid,
           (2 * rms < peak) == (4 * rms * rms < peak * peak))
    verify("fallback guarantees half the peak RMS and retains threshold ties", valid,
           And(peak <= 2 * out, Implies(peak == 2 * rms, out == rms)))
    verify("mix alone loses opposite polarities", And(levels, x == peak, peak > 0),
           (x + (-x)) >= peak, negative=True)


def repeated_input():
    bits = BitVec("float32", 32)
    silent = (bits & 0x7fffffff) == 0
    verify("both Float32 zeros have zero magnitude", silent,
           Or(bits == 0, bits == 0x80000000))
    verify("byte comparison can treat silence as sound", silent, bits == 0, negative=True)

    repeats, restarts = Ints("repeats restarts")
    same, stopped = Bools("same stopped")
    valid = And(repeats >= 0, Or(stopped, repeats < 2), 0 <= restarts, restarts <= 2,
                Implies(stopped, restarts == 2))
    trigger = And(same, repeats + 1 >= 2, Not(stopped))
    restart = And(trigger, restarts < 2)
    give_up = And(trigger, restarts == 2)
    next_repeats = If(Or(Not(same), trigger), 0, repeats + 1)
    next_restarts = restarts + If(restart, 1, 0)
    done = Or(stopped, give_up)
    verify("restart bound and repeat counter are inductive", valid,
           And(next_repeats >= 0, Or(done, next_repeats < 2), next_restarts >= 0,
               next_restarts <= 2, Implies(done, next_restarts == 2)))
    verify("give up only once and never restart thereafter", And(valid, stopped),
           And(done, Not(give_up), Not(restart)))
    verify("fresh sound breaks a run without resetting the restart budget", And(valid, Not(same)),
           And(next_repeats == 0, next_restarts == restarts, done == stopped))


def clock():
    # Keep the numerator remainder in input-rate units. The induction
    # invariant expresses the total conversion, regardless of packet sizes.
    rate, sent, emitted, phase, size, produced, residue = Ints(
        "rate sent emitted phase packet produced residue")
    verify("rational resampling starts aligned",
           And(rate > 0, sent == 0, emitted == 0, phase == 0),
           And(sent * 16000 == emitted * rate + phase, 0 <= phase, phase < rate))
    prefix = And(rate > 0, sent >= 0, emitted >= 0, 0 <= phase, phase < rate,
                 sent * 16000 == emitted * rate + phase)
    step = And(prefix, size > 0, 0 <= residue, residue < rate,
               phase + 16000 * size == produced * rate + residue)
    verify("carried remainder preserves duration across a packet", step,
           And(produced >= 0, (sent + size) * 16000 == (emitted + produced) * rate + residue))
    verify("any exact 400 ms prefix yields 6400 reference frames",
           And(prefix, 5 * sent == 2 * rate), And(emitted == 6400, phase == 0))
    verify("packet-local truncation loses frames", And(rate == 48000, size > 0, size <= 100),
           (3 * size * 16000) / rate == 3 * ((size * 16000) / rate), negative=True)
    total, withheld = Ints("total withheld")
    verify("tail loss moves the acceptance boundary",
           And(total >= 6400, 0 <= withheld, withheld <= total),
           (total - withheld < 6400) == (withheld > total - 6400))
    verify("48 kHz witness fails duration admission", And(total == 6400, withheld == 48),
           total - withheld >= 6400, negative=True)


def packets():
    seen, missed, length, saved = Ints("seen missed length saved")
    discontinuous, silent = Bools("discontinuous silent")
    bounds = And(seen >= 0, length > 0, missed >= 0, missed <= If(seen > 0, seen - 1, 0))
    gap = And(discontinuous, seen > 0)
    count = missed + If(gap, 1, 0)
    verify("only later packets can increase the dropout count", bounds,
           And(count <= seen, Implies(seen == 0, count == 0)))
    verify("positive lengths place later packet boundaries strictly inside the new prefix",
           And(bounds, saved >= seen, gap), And(saved > 0, saved < saved + length))
    verify("one marker per dropout suffices for warning", bounds,
           (count > 0) == Or(missed > 0, gap))
    verify("logging alone omits the first midstream warning",
           And(bounds, seen > 0, missed == 0, discontinuous, Not(silent)),
           (missed > 0) == (count > 0), negative=True)


if __name__ == "__main__":
    layout()
    mixing()
    repeated_input()
    clock()
    packets()
