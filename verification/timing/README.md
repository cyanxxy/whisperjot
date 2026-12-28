# Cancellation and request deadlines

**Mac update, 2026-12-28.** The sections below preserve the original failures. The
[Mac lifecycle suite](../lifecycle/README.md#uploads-and-transcription)
now checks the monotonic continuation budget, cancellation on a buffered
reply and a fresh eligibility check on wake. Zero of 87 expired wakes
reached the second send. No clock on the host was changed.

## Original observations

Esc ends a dictation. It should also prevent a fresh upload while the
client is waiting to retry. A retry inside a request should start only
while that request still has time. Two checks fail even though all 110
decisions about **entering** a wait agree on both platforms.

All recordings, HTTP replies and delays here are synthetic. Request
preparation, a local transport receiving a request, a provider receiving
audio and an insertion at the cursor are four different observations.

## Esc during a Mac rate limit wait

The [Swift test](../../macos/JotCore/Tests/JotCoreTests/TimingVerificationTests.swift)
starts a short recording through the real coordinator. A test service
uses the shared [EngineHTTP](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
with an intercepted URL. A 429 reply asks for a one-second wait. Once
the wait rule runs, the coordinator handles Esc.

* All 12 sessions prepared another request after Esc. The number that
  entered the local URL protocol varied between runs. The test counts
  each stage separately. No provider was contacted.
* All 12 coordinators stayed cancelled, removed the short recording
  and inserted nothing. A separate 32-case test cancels the caller
  inside the wait rule. It counted 64 request preparations.
* In [Windows Core](../../windows/tests/WhisperJot.Core.Tests/Transcription/TimingVerificationTests.cs),
  the OpenRouter engine stopped after one request with Esc at 0, 1, 500
  and 999 ms. The short recording was removed with no insertion.

Swift deliberately swallows the interrupted sleep to preserve retryable
error mapping. It then builds another request.
[TimeoutPolicy.withDeadline](../../macos/JotCore/Sources/TranscriptionClient/TimeoutPolicy.swift)
starts a separate worker before registering cancellation. The worker
can reach the transport before cancellation takes effect. Tests for
the final session state alone miss that dispatch.

## A retry wakes too late

Give a request 32 seconds. Spend 29 on the first attempt and receive a
one-second retry hint. The wait fits. If the task wakes three seconds
later, no time remains. Both clients clamp the remainder to zero and
call the send routine anyway.

* [Windows EngineHttp](../../windows/src/WhisperJot.Core/Transcription/EngineHttp.cs)
  ran with a fake clock and an in-memory handler. At 1,000 and 2,999 ms
  after the first reply the resend was timely. At 3,000, 3,001, 4,000
  and 60,000 ms the handler still saw a second request and its immediate
  reply was accepted.
* The [Swift probe](mac.py) compiles the working tree's body overload
  of `post`, `inlineWait`, the wait cap and header parser. It replaces
  clock reads, sleep, logging and transport, and runs on one actor.
  Across 660 combinations of 11 initial durations, ten hints and six
  wake delays, 318 waits qualified. **All 87 expired wakes** passed
  zero to the send routine. All other waits and budgets agreed with
  the millisecond oracle. The probe ends at that call.

This happens after a valid initial wait decision. The separate
[Windows Gemini issue](../continuation/README.md#windows-can-resend-after-the-deadline)
can already occur with an on-time wake because its inner helper gives
the resend a fresh timer.

## Conditional risks

**A wall clock adjustment can change which words survive.** The
[Swift interaction loop](../../macos/JotCore/Sources/TranscriptionClient/GeminiClient.swift)
subtracts two dates to budget the next round. Changing the injected
clock adjusted 44 of 63 budget sequences relative to a steady clock.
Twelve stopped with just `first` when `last` could still fit. Eight
resumed with at most two seconds left. The other differences changed
the timeout without crossing the guard. All nine zero-adjustment
controls agreed. The machine clock was untouched.

**A transport can return an answer after a cancellation signal.** At
each of five rounds, the scripted sender cancelled the caller before
returning either completion or a resumable reply. Both clients accepted
or continued in all ten cases apiece. The Swift probe supplies the
interaction callback directly. On Windows, an HTTP handler observed
the cancelled token before handing back an already buffered response.
When a request timer fired instead, the same handler supplied words at
32,000 and 32,001 ms on both the first and second rounds. All four
late answers were accepted. The four earlier controls succeeded.

These outcomes require a sender that delivers despite the signal.
[HttpTransport](../../windows/src/WhisperJot.Core/Transcription/HttpTransport.cs)
maps a thrown cancellation. With a cooperative hanging handler the
first Windows request timed out and a timed-out second round preserved
the earlier words as partial. See also the
[cooperative cancellation checks](../continuation/README.md#evidence-and-bounds).
The buffered tests end at the client. Actual network delivery, provider
processing and user-visible insertion after a late reply remain open.

## How long can retries take?

The [F7 design](../../docs/design/product-reliability.md) still specifies
the greater of 30 seconds and twice the recording length. The
[shared vector](../../shared/vectors/timeout-policy.json) and both
implementations use 30 seconds plus a quarter of the duration **per
request**. This report uses the implemented policy. It assumes no
single deadline for a dictation spanning multiple requests.

For eight seconds of audio, a transient failure, empty answer and
recovery received three 32-second budgets in Swift. The Windows OpenAI
test spent 31 simulated seconds on each and 500 ms between the first
two, then received the final words at 93.5 seconds.

The [180-send Gemini fixture](../hints/README.md#request-bound) combines
three passes, three vocabulary choices and two language choices. These
18 combinations each start their own five-round interaction. Earlier
rounds return immediately. Only the fifth round consumes simulated time.

| Windows script | Elapsed including one 500 ms backoff |
| --- | ---: |
| 31 seconds for each final reply | 558.5 s |
| 31 seconds each for the preceding 429 and the final reply | 1,116.5 s |
| Combined allowance with one 32-second budget per interaction | 576.5 s |

The second script reproduces the existing Windows Gemini deadline issue
at scale. These are constructed executions with zero-delay retry hints,
no encoding time and no real network. They give no estimate of typical
latency.

## Evidence and bounds

[Seventeen Z3 obligations](prove.py) cover exact real elapsed time,
admission slack, duration bounds, adjustment direction, round and
profile budgets, first-writer stability and cooperative cancellation.
Ten negative controls require concrete witnesses. If each attempt fits
its assigned time and timers wake punctually, the last entered round
of a Windows Gemini interaction with a fresh timer consumes at most
twice the initial budget plus eight seconds including all earlier rounds.
The profile sums rely on the [request rank proof](../hints/prove.py).
These bounds exclude unrelated work, rounding, OS stalls and scheduling
delays. Solver results apply to the formulas. Source correspondence
rests on review and the native tests.

The [order model](check.py) enumerates 748 orders after an interrupted
wait has already led to worker and timer creation. It assumes one waiter,
a single worker check before dispatch and serialized latch resolutions.
In 84 orders the worker dispatched but the cancellation answer won.
Every stored value stayed stable. Replacing the first answer with
later answers broke 468 orders. The counts are possibilities in the
model, never probabilities. Twelve native [BoundedResult](../../macos/JotCore/Sources/Support/BoundedResult.swift)
checks permute three resolutions with a waiter task requested before
or a read after resolution. Scheduling the waiter does not guarantee
it parks before the first write.

In a disposable copy, changing the strict wait guard to admit equality
made the new 110-case checks fail in both implementations. The Swift
test identified all four equalities in its grid. The Windows test stops
at the first mismatch.

## Reproduction

Run `./scripts/verify.sh` or use the following from the root with .NET 10
on the path. The Mac regression cases also run in
`./scripts/verify-dictation.sh`.

```bash
python3 -m verification.timing.check
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.timing.prove
python3 -m verification.timing.mac
JOT_VERIFY=1 ./macos/scripts/test.sh --filter TimingVerificationTests
(
  JOT_HINT_CASES="$(mktemp)"
  trap 'rm -f "$JOT_HINT_CASES"' EXIT
  export JOT_HINT_CASES
  python3 verification/hints/cases.py > "$JOT_HINT_CASES"
  cd windows
  dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
    --filter-class '*TimingVerificationTests' --minimum-expected-tests 8
)
```
