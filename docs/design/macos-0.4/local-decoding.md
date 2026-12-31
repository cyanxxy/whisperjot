# Mac 0.4 · Decoding on this Mac

Both issues were traced in the 0.3.5 source (`be40869`) and the pinned
FluidAudio 0.18.5 (`84f3724`). No Core ML failure or slow retry was reproduced
on hardware.

## L1 · Parakeet can return a transcript with a hole and call it complete · High

Hold the key for 40 s with Parakeet live. FluidAudio's `SlidingWindowAsrManager`
decodes 11 s steps with 2 s of context on each side.

1. The first window reads 0–13 s and succeeds. The second reads 9–24 s and its
   prediction throws.
2. The manager counts the failure, resets its decoder and continues. The third
   window reads 20–35 s, so no successful window read 13–20 s.
3. `finish()` throws only when no window succeeded. Here it logs a warning and
   returns the remaining words.
4. The [live transcriber](../../../macos/JotCore/Sources/TranscriptionClient/Engines/ParakeetLiveTranscriber.swift)
   compares bytes handed to the manager with frames on disk. They match,
   because delivery is not decoding. The text is inserted as complete, with no
   warning, and Return may follow.

A buffer that fails conversion is worse. Its samples are dropped and the
failure is not counted at all. The [boosted batch path](../../../macos/JotCore/Sources/TranscriptionClient/Engines/ParakeetVocabulary.swift)
uses the same manager and accepts any nonempty text. Its read loop also stops
quietly on a failed allocation or an empty read. The plain decoder behind it
propagates inference errors.

### Choice of evidence

The first design observed token updates. In an installed-model check,
that changed one of 66 generated utterances. The extra subscriber caused
the decoder to retain an earlier word boundary and drop a word.
Restricting the feature to one 11-second window would have excluded longer
dictations from Live and vocabulary boosting.

The revised [window coverage spec](window-coverage.md) counts successful
transcription updates without changing the merge decisions. With the
installed v3 model the original and checked paths produced identical text
in all 66 comparisons. The [replay and proof](../../../verification/watchdog/README.md#text-from-overlapping-decoder-windows)
also cover failed windows, strict input conversion and late cancellation.

## L2 · A background retry can hold up a new dictation · High when it occurs

This needs all of the following: GGUF or TinyASR is selected, a recording for
that same service is waiting, and its decode is still running when the user
finishes a new dictation. Waiting recordings come from an interrupted session,
sleep, a missing pack or an earlier local failure. Decode times for each model
and Mac are **unmeasured**, so frequency is unknown.

1. A drain starts on a ten-minute recording. The
   [GGUF runtime](../../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFEngine.swift)
   and [TinyASR runtime](../../../macos/JotCore/Sources/TranscriptionClient/TinyASR/TinyASRRuntime.swift)
   are actors that decode without suspending. The call can hold the actor for
   almost its whole 180 s deadline.
2. The user dictates 5 s. That request gets 31.25 s, and the clock starts before
   it enters the actor. Nothing tells the retry to stop.
3. If the retry outlasts the wait, the dictation fails with `local_model`. GGUF
   tries once more, about 63 s in total. TinyASR does not. If the actor frees up
   just in time, the run has only the remaining seconds and can return a
   partial transcript.

The audio is kept, but the user waits and gets no text. Launch recovery and a
manual Retry hold the same actor.

### Required behavior

- A dictation always goes ahead of saved recordings on the same runtime. When
  it asks for the runtime, stop the saved recording's run, let the native call
  return, then decode the dictation.
- Trigger this at the transcription request, not at key-down. A short tap,
  silence or a dictation on another service must not throw away background work.
- Once native work starts, the runtime stays occupied until the call has
  returned. A request that
  timed out or was cancelled is over sooner, because
  [`withDeadline`](../../../macos/JotCore/Sources/TranscriptionClient/TimeoutPolicy.swift)
  does not wait for work that ignores cancellation. Its end frees nothing.
- A dictation's deadline includes its wait. When it expires, the dictation fails
  at once, never enters the runtime and is not sent a second time.
- After the last waiting dictation finishes, decode the saved recording again
  from its audio. Keep its captured model, language and destination. Each run
  gets a fresh deadline that excludes the wait.
- Look again when a saved recording gets its turn. Do not decode it if its audio
  is gone or its caller cancelled. If the user switched service, leave the row
  waiting, unless they pressed Retry, which names its service.
- Giving way is not a failure. It must not spend an attempt, change the row,
  save a partial result or show a notice.
- If the saved recording finished just before it was told to stop, keep its
  answer.
- Loading a model ahead of a dictation takes a turn too. Skip it while the
  runtime is busy.
- Never free or share a native session while a call is inside it. Dictations
  keep their present order.

### Saved recordings waiting for a stalled runtime

The first implementation put the saved recording's timer after it acquired
the runtime. Hold a prewarm or a timed-out native call open, press Retry
on that runtime and switch to a working service. The old waiter keeps
[RetryQueue](../../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift)
busy across all services. The same wait at launch can prevent
[recovery](../../../macos/JotCore/Sources/HistoryStore/RecoveryScanner.swift)
from returning and the queue from starting.

- Bound admission separately from decoding. Accumulate only the time
  spent waiting, measured by a monotonic clock. The total waiting budget
  is the recording's existing request deadline. Pause that budget while
  the model runs. Preemption must not renew it. Each admitted run still
  gets its full decode deadline.
- The grant, cancellation and admission timeout race has one winner. A
  withdrawn waiter cannot enter on a late grant. A granted waiter that
  expires or is cancelled before entry releases the unused turn immediately,
  as does a missing recording or switched service. After entry, only the
  native call's actual return releases its runtime. Expiring a waiter
  leaves other owners and their callbacks intact.
- An admission timeout defers the saved request. Preserve the recording,
  any existing words, original destination, automatic or manual eligibility,
  attempt count and retry dates. A failed manual attempt cannot become
  automatic. If the user pressed Retry, tell them the local model is
  busy and Retry remains available. At launch make an eligible interruption
  visible and keep older interruptions manual. Do not retry every waiting
  row in turn against the same stalled owner.
- Finish the blocked pass and release the shared queue. Coalesce pending
  triggers and late arrivals for the same stalled provider without
  restarting them immediately, including the launch drain following a
  deferred recovery. Preserve pending work for a different provider.
  Both that work and a manual Retry on a different provider must be able
  to proceed before the stalled runtime returns. An eligible request on
  a later trigger may run once after the runtime becomes available.
- A configuration repair during a stalled pass can be the only signal
  admitting rows marked `model`. Remember that eligibility for the next
  full drain on the same local provider during this run. This applies
  both to a repair already being handled and one pending behind automatic
  or manual work. Never start a second wait immediately, extend it to
  another provider or broaden a single-recording catch-up. Keep the
  existing destination, manual-only, delay, readiness and budget checks.
  Consume the repair once. A second stall keeps it for a later pass.

Attribute configuration signals when received. If service A stalls,
remember both its in-progress and pending model repair for A alone,
even when B is selected before expiry. Only B's own signals and general
triggers apply to B. Coalesce configuration changes for each provider.
A single-row catch-up cannot consume a deferred repair or broaden its
selection. A repair queued behind a stalled catch-up is still deferred.
Consume a deferred repair at the start of the next full pass for that
provider, including empty, all-skipped, failed and switch-interrupted
passes. Only another admission expiry defers it again. A manual Retry
does not consume it. A new refusal must still block automatic work under
the [service readiness rules](selection.md) until the cause is fixed.

### Mechanism

[`LocalTurn`](../../../macos/JotCore/Sources/TranscriptionClient/Engines/LocalTurn.swift)
is one small actor per runtime. It knows who holds the runtime, who waits and
the native task inside. Registering a dictation and stopping the saved run is
one step. So is finding nobody waiting and taking the turn.

The turn sits inside the engines, not around the shared service. The service
only sees the request, which can end while the native call continues. Each
engine passes its native call to the turn, which runs it in its own task and
frees the runtime when that task ends.

`transcribeSaved`, which the queue and launch recovery already share, marks the
context as saved. Every other request counts as a dictation. The restart loop
is inside the turn, so a stop never reaches the queue, whose
[RetryDisposition](../../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift)
would turn a `CancellationError` into a permanent `retry_unexpected`. After a
switch of service the turn throws `.offline`, which the queue already reads as
“leave every row as it is”.

For a saved recording, the turn subtracts the elapsed wait on every grant.
The timer removes only its own waiting continuation. If the grant won the
race, the caller checks the remaining budget before entering. On expiry
`AdmissionExpired` bypasses failure classification. A drain stops without
writing the row, Retry reports a busy model, and recovery queues the latest
interruption under `local_busy` and skips the redundant launch attempt on
that service.

GGUF now makes one attempt per request, as TinyASR does. Its fallback from the
GPU to the CPU is inside that attempt and stays. A cancelled GGUF request stops
before it loads a model and before it falls back.

Do not add a second model instance or suspend inside a native run. The first
doubles memory, and the second breaks the rule that a TinyASR file must be
freed before its model.

### Limits

- The pinned `transcribe.h` (`af4ea6d`, and upstream on 2026-12-31) says a GGUF
  encoder pass cannot be interrupted. Neither can a model load. If one outlasts
  the dictation's deadline, the dictation fails with its audio kept.
- A native call that never returns blocks its own runtime until the app
  restarts. Saved admission and foreground deadlines bound the effect on
  callers. No application deadline can force the underlying call to end.
- A failed load is no longer tried a second time half a second later.
- Frequent dictation can delay a long recording. It stays saved if its
  admission budget expires before there is a long enough gap.
- Launch recovery files a row whose service was switched under `offline`. It is
  kept and goes out when its service is chosen again.
- Unloading and TinyASR's check of a new pack do not take a turn. The runtime
  actor still keeps them apart from a run.

### Checks

1. **Turn.** [LocalTurnTests](../../../macos/JotCore/Tests/JotCoreTests/LocalTurnTests.swift)
   use a model whose calls return only when told to. They cover a dictation
   arriving before, during and just after a saved run, two dictations, Esc while
   waiting, caller cancellation, a call that outlives its deadline, a stalled
   call with exactly one attempt, and loading ahead. The shipping GGUF and
   TinyASR engines run against hollow model files, so reaching the runtime
   without a turn fails the test.
2. **Whole dictation.** [LocalTurnEndToEndTests](../../../macos/JotCore/Tests/JotCoreTests/LocalTurnEndToEndTests.swift)
   use the real service, coordinator, queue, recovery and a temporary History
   store. The dictation is inserted before a drain, launch recovery or manual
   Retry resumes. The saved row is unchanged until it recovers once. Rows are
   also deleted, and the service switched, while they wait.
3. **Installed models, opt-in.** On 2026-12-31 the [TinyASR test](../../../macos/JotCore/Tests/JotCoreTests/EndToEndDictationTests.swift)
   interrupted a ten-minute request at admission, decoded the short
   dictation and recovered all four expected phrases after restarting
   the saved recording. SenseVoice Small Q8_0 on Metal transcribed a short
   synthetic command exactly and made mistakes on 45 seconds of repeated
   speech. With a three-second deadline it marked a 601-second clip partial
   after about 2.1 seconds. A separate GGUF probe asked for a short dictation
   at admission of a saved 45-second clip. The short answer arrived first.
   The restarted clip and the short command matched their uninterrupted
   references. These checks do not establish device-independent timing
   bounds or guarantee interruption at a particular native instruction.
4. **Model.** [verification/turn](../../../verification/turn/README.md) explores
   one saved recording and up to two dictations in every order, with deadlines,
   cancellation, failures, deletion and a switch of service.
5. **Stalled admission.** Hold prewarm and an expired native call on
   separate gates. Drive timeout, grant and cancellation in all legal
   orders using a controlled deadline. Cover a queued row, manual Retry
   and launch recovery. Assert unchanged audio and retry budget, completion
   on another provider while the first gate is still closed, no late
   decode, and successful later recovery. Include two waiting recordings
   and repeated preemption.
   Include a repair just before and during the wait. Verify a later
   network or launch trigger admits the repaired local row exactly
   once, while an unrelated service's model failure stays untouched.
   A fresh model failure after that drain still needs its own repair.
6. **Negative controls.** Retain the nine existing controls. The model
   must also reject an unbounded saved waiter, release of a still occupied
   runtime and a deferred request charged as an attempt.

Eventual recognition requires the native call to return. Expiry of a
waiting request and progress on other services must be independent of
that assumption. The model does not predict model speed, memory pressure
or GPU scheduling.
