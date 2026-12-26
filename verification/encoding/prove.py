"""Frame coverage and byte accounting, RFC 9639 and RFC 4648, checked 2026-12-26."""

from z3 import And, Bool, If, Implies, Ints, Not, Or, Solver, get_version_string, sat

from verification.audio.prove import verify


def witness(name, condition):
    solver = Solver()
    solver.set(timeout=10_000)
    solver.add(condition)
    if solver.check() != sat:
        raise RuntimeError(f"review sizing witness: {name}")
    print(f"WITNESS {name}: {solver.model()}")


def flac():
    # Fixed predictors, history in order from newest to oldest. The
    # decoder restores via forward differences, independently of the
    # closed-form coefficients used by the encoder.
    x, a, b, c, d = Ints("sample prior1 prior2 prior3 prior4")
    samples = And(*(And(-32768 <= s, s <= 32767) for s in (x, a, b, c, d)))
    residuals = [x, x - a, x - 2*a + b, x - 3*a + 3*b - c, x - 4*a + 6*b - 4*c + d]
    deltas = [a, a-b, (a-b) - (b-c), ((a-b) - (b-c)) - ((b-c) - (c-d))]
    for order, residual in enumerate(residuals):
        restored = residual + sum(deltas[:order])
        # Every intermediate sum is also bounded by 16 times 32,768
        # by the sum of absolute coefficients.
        verify(f"order {order} restores the sample and fits a signed 32-bit residual", samples,
               And(restored == x, -524288 <= residual, residual <= 524288))
    verify("an incorrect fourth-order coefficient changes a sample", samples,
           residuals[4] + b + sum(deltas) == x, negative=True)

    value, = Ints("residual")
    valid = And(-524288 <= value, value <= 524288)
    folded = If(value >= 0, 2 * value, -2 * value - 1)
    unfolded = If(folded % 2 == 0, folded / 2, -(folded / 2) - 1)
    verify("signed folding inverts both signs and bounds the largest partition sum",
           valid, And(folded >= 0, unfolded == value, folded * 4096 < 2**63))
    for k in range(15):
        scale = 1 << k
        quotient, remainder = folded / scale, folded % scale
        verify(f"Rice parameter {k} round trips with an exact bit cost", valid,
               And(quotient * scale + remainder == folded, 0 <= remainder, remainder < scale,
                   (quotient + 1 + k) * 4096 + 70 < 2**63))

    block, warm, p, j = Ints("block warmup partition position")
    for order in range(5):
        parts = 1 << order
        width = block / parts
        domain = And(1 <= block, block <= 4096, 0 <= warm, warm <= 4,
                     block % parts == 0, width > warm, 0 <= p, p < parts)
        left = If(p == 0, 0, p * width - warm)
        count = If(p == 0, width - warm, width)
        verify(f"partition order {order} has no gaps and ends after the last residual",
               domain, And(0 <= left, count > 0, left + count == (p + 1) * width - warm,
                           left + count <= block - warm, Implies(p == parts - 1, left + count == block - warm)))
        verify(f"partition order {order} contains every remaining sample at its unique index",
               And(domain, 0 <= j, j < block - warm),
               And(left <= j, j < left + count) == ((j + warm) / width == p))
    verify("forgetting the warm-up overruns the residual",
           And(block > warm, 1 <= warm, warm <= 4), block <= block - warm, negative=True)

    bits, pending = Ints("written_bits pending_bits")
    verify("the subframe after byte alignment cannot exceed verbatim storage",
           And(1 <= block, block <= 4096, 0 <= bits, bits <= 16 * block),
           (8 + bits + 7) / 8 <= 1 + 2 * block)
    verify("the packed bit buffer never needs more than 39 bits after splitting wide writes",
           And(0 <= pending, pending < 8, 0 <= bits, bits <= 32),
           And(pending + bits <= 39, 0 <= (pending + bits) % 8, (pending + bits) % 8 < 8))


def split():
    n, start, j, candidate = Ints("samples cursor index best")
    mid = n / 2
    radius = If(n / 4 < 80_000, n / 4, 80_000)
    valid = And(n >= 2, n <= 9_600_000)
    scan = And(valid, radius >= 1600, mid - radius <= candidate, candidate + 1600 <= mid + radius)
    cut = candidate + 800
    verify("the Mac quiet window and cut stay inside a 16 kHz recording", scan,
           And(0 <= candidate, candidate + 1600 <= n, 0 < cut, cut < n))
    verify("the 100 ms energy sum fits signed 64 bits", True, 1600 * 32768**2 < 2**63)
    verify("either side of the quiet cut is at most 305 seconds", scan,
           And(cut <= 4_880_000, n - cut <= 4_880_000))
    verify("the midpoint fallback also makes two nonempty parts", valid, And(0 < mid, mid < n))
    def contains(a, b):
        return If(And(a <= j, j < b), 1, 0)
    verify("the split covers each input index exactly once", scan,
           contains(0, cut) + contains(cut, n) == contains(0, n))
    verify("losing a frame between parts is observable", scan,
           contains(0, cut) + contains(cut + 1, n) == contains(0, n), negative=True)
    end = If(start + 65536 < n, start + 65536, n)
    verify("a full read makes progress without crossing a requested end",
           And(valid, 0 <= start, start < n), And(start < end, end <= n, n - end < n - start))


def limits():
    n, plus, overhead, frames = Ints("audio_bytes plus_count other_bytes frames")
    valid = And(n >= 0, n <= 32_000_000)
    encoded = 4 * ((n + 2) / 3)
    ceiling = 20_000_000
    budget = ceiling - 65536
    verify("base64 ceiling permits exactly the audio sizes through 14,950,848 bytes",
           valid, (encoded <= budget) == (n <= 14_950_848))
    verify("base64 grouping includes one or two leftover bytes", valid,
           And(encoded % 4 == 0, encoded * 3 >= 4 * n, encoded * 3 <= 4 * n + 8, encoded < 2**31))
    verify("the fixed reserve works for unescaped base64 and a bounded envelope",
           And(valid, encoded <= budget, 0 <= overhead, overhead <= 65536), encoded + overhead <= ceiling)
    total = encoded + 5 * plus + overhead
    verify("each escaped plus spends five extra bytes from the remaining budget",
           And(valid, 0 <= plus, plus <= encoded, overhead >= 0),
           (total <= ceiling) == (5 * plus <= ceiling - encoded - overhead))
    witness("the Windows request passes preflight and exceeds the local ceiling",
            And(n == 14_417_496, plus == 299_649, overhead == 169, encoded <= budget, total == 20_721_742))
    verify("rounding base64 down can admit oversized input",
           And(valid, n > 0), Implies(4 * (n / 3) <= budget, encoded <= budget), negative=True)
    capped = And(0 <= frames, frames <= 9_600_000)
    flac_bound = 42 + 2 * frames + 13 * ((frames + 4095) / 4096)
    verify("the Windows frame number fits three coded bytes at the recording cap", capped,
           (frames + 4095) / 4096 <= 65536)
    verify("the Windows worst-case FLAC and canonical WAV fit the multipart budget", capped,
           And(flac_bound <= 26_214_400 - 65536, 44 + 2 * frames <= 26_214_400 - 65536))
    verify("a 24 kHz mono WAV crosses the 16 kHz duration test above 400 seconds",
           And(frames >= 0, frames <= 24_000 * 600),
           ((44 + 2 * frames) - 44 > 32_000 * 600) == (frames > 24_000 * 400))
    verify("a ten-minute 24 kHz WAV fits the separate Meta byte budget",
           And(0 <= frames, frames <= 24_000 * 600), 44 + 2 * frames <= 32_000_000 - 65536)
    google_before, google_after = Bool("google_at_encode"), Bool("google_at_send")
    wav = Not(google_before)
    verify("the OpenRouter format agrees exactly when both selections use the same family",
           True, (wav == Not(google_after)) == (google_before == google_after))


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    flac()
    split()
    limits()
