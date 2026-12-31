# Mac 0.4 · Speech detector availability

## S1 · A cold detector can block dictation after its deadline · High

In 0.3.5 (`be40869`), release the dictation key while an installed
Silero model is still loading. [The detector](../../../macos/JotCore/Sources/TranscriptionClient/SpeechGate.swift)
waits 1.5 seconds in `ready()`, ignores the result and calls `adopt()`.
That method waits for the same load again with no deadline. The caller
can remain in processing before the transcription request even starts.
Both live delivery and batch requests use this detector, as does recovery.

[TimeoutPolicy.withDeadline](../../../macos/JotCore/Sources/TranscriptionClient/TimeoutPolicy.swift)
uses independent work and timer tasks. The first call to resolve
[BoundedResult](../../../macos/JotCore/Sources/Support/BoundedResult.swift)
wins. Cancelling the losing waiter does not require the shared load to
finish. The second await in the caller defeats that property. A task
group that joins a stalled load on scope exit would also violate it.

**Conditional recording loss.** The pinned [FluidAudio 0.18.5 file
reader](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/AudioConverter.swift#L158-L184)
can treat a failed last read after a successful read as end of input.
This accommodates uncertain lengths in compressed files. For the app's
16 kHz mono PCM master it can leave only the quiet prefix of an otherwise
voiced recording. The detector could then veto speech and the coordinator
would discard the file. The frequency of such failures is unknown.
Checked against [AVAudioFile.read](https://developer.apple.com/documentation/avfaudio/avaudiofile/read(into:framecount:))
and the pinned source on 2026-12-31.

**Required behavior**

- Start at most one load. Use a cached detector immediately and an
  in-time result directly, regardless of background task order. One
  owner caches late success, remembers actual failure and retires the
  load. On timeout, failure or absence return undecided without another
  wait. Never download during dictation or log audio, words or secrets.
- Neither timeout nor caller cancellation may cancel the shared load
  or mark it unavailable. Check cancellation before starting the wait,
  at scan boundaries and before and after the service's detector call.
  A cancelled caller cannot enter the wrapped service. Late completion
  cannot revive its dictation. Keep the public protocols unchanged.
- Only a complete, valid negative scan can establish silence. Use the
  app's [strict capture reader](../../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFEngine.swift)
  to check the expected frame count. A short read, read failure,
  empty file, non-mono or non-16 kHz input yields an undecided verdict.
  The latter two can occur with custom replay files. Reject
  nonfinite probabilities and values outside zero through one as
  undecided. This is a defensive case. There is no evidence that a
  healthy model emitted an invalid probability. Keep the 0.4 threshold
  and the first valid hit rule.

**Checks**

1. Use internal gates for the loader and deadline. Keep
   the loader blocked while observing the first caller finish. Release
   it separately and show that a later caller uses the loaded result
   with one load in total after timeout and after cancellation. Cover
   early success, cached failure and two concurrent waiters. Never depend on
   simulated Core ML latency or a wall-clock sleep for ordering.
2. Script both a batch spy that ignores cancellation and a plausible
   live answer. After timeout, expect one delivery and matching saved
   words, with one batch call only on the batch path. Esc during the wait
   followed by late success leaves the session cancelled, with no new
   row, request, fallback or insertion. Preserve the existing valid
   negative controls on both paths and missing-model and manual bypass.
3. Inject a failed final read after a quiet block and truncate a real
   synthetic CAF during a read. Expect undecided in both cases.
   Test NaN, both infinities, −0.001 and 1.001 in all three positions
   of a quiet scan, an empty input, valid negative zero and a valid hit
   followed by an uninspected invalid value. Include the nearest values
   outside zero through one, both endpoints and invalid before a hit.
   Keep the existing
   [threshold and tail cases](../../../verification/speech/README.md).
4. Model two waiters, load success or failure, deadlines and cancellation
   in every valid order. Prove one load, at most one settlement per
   waiter, immediate cache reuse, no service call after cancellation
   and no retry after actual load failure. A valid negative requires
   a complete read and all scores below threshold. Require counterexamples
   for waiting twice, cancelling the shared load, accepting a truncated
   prefix and treating invalid scores as either silence or speech.

**Existing live policy.** [Privacy](../../PRIVACY.md#what-leaves-your-machine-the-complete-list)
explains that the detector suppresses live hallucinations. The current
[coordinator test](../../../macos/JotCore/Tests/JotCoreTests/DictationCoordinatorTests.swift)
and [delivery proof](../../../verification/dictation/Delivery.lean)
expect silence even if the live model supplied plausible text.
[F9b](../product-reliability.md) describes an empty answer and a playable
History row. The [separate decision for conflicting evidence](disputed-speech.md)
governs retention. This detector change preserves the veto on delivery.

The bound applies to waiting for the model. The checks do not measure
Core ML execution time, scheduler delays, physical microphone behavior
or the accuracy of Silero on real speech.
