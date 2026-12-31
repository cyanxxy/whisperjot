# L1 revision • Preserve recognition across Parakeet window boundaries

The initial [L1 design](local-decoding.md) proved that a token subscriber
can detect a missed window. A real v3 comparison on this Mac then found
one dropped word in 66 synthetic clips when the subscriber was present.
Subscribing changes the decoder’s stable token floor. A single-window cap
would also remove vocabulary boosting from ordinary longer dictations.

## Revised acceptance criteria

Preserve the normal word-merging algorithm across all windows. Do not
subscribe to token updates or impose a single-window limit in production.
The same decoder instance that generated the text must provide evidence
of successful processing. Keep the existing live preview and boosted
batch paths on clean multi-window clips. On a missing or excess update,
failed input conversion, short read, cancelled job or failed finish, the
candidate is unusable. Never deliver or mark it complete, and never
auto-submit it. A failed live decode can retry the master once with the
plain decoder. An unrelated clip of the same length must remain eligible
for vocabulary boosting. A user cancellation cannot start another decode.

This rule depends on an exact upstream implementation. Pin the already
used [FluidAudio 0.18.5](https://github.com/FluidInference/FluidAudio/tree/84f3724aa6fd7b53cb90360270acdf0276665fb4).
Check the following assumptions on every dependency upgrade.

- The only accepted input is non-interleaved Float32, mono at 16 kHz.
  The application allocates the buffer, checks its channel and copies
  exactly its frame length. On this path the
  [converter](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/AudioConverter.swift)
  copies directly without resampling. Unknown formats must never reach
  this path. Keep the byte and master-file length checks independent.
- [SlidingWindowAsrManager](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/SlidingWindowAsrManager.swift)
  uses an unbounded input stream. Each processed center advances by the
  configured chunk size, except the final short center. Exactly one
  transcription update is emitted on success, including silent windows.
  No error path emits an update. A missing update forces fallback even
  if other windows returned text.
- Subscribe to the unbounded transcription stream once, before feeding,
  and forward preview text without competing consumers. For N submitted
  frames, expect the ceiling of N divided by the configured chunk length.
  Wait for finish to join the recognizer. Close its update stream using
  the manager’s cancel operation after finish, then drain the consumer
  before inspecting the count. An external cancellation always wins.
  No timer, scheduler tick or absence of partial words implies completion.

## Release evidence

1. Replay first, middle and last window failures, an early return,
   failed buffer construction, short reads, duplicate or absent updates,
   silence, task cancellation, stalled output and late delivery. A probe
   bound to the pinned source must fail on an unsupported input format,
   dropping input or an extra publication path.
2. Run the installed v3 decoder on the same 66 generated clips and compare
   actual accepted text with the original unsubscribed path. Require zero
   differences. Include both sides of the first and later chunk boundaries,
   silent windows and a short tail. Check that long Live and boosted batch
   remain eligible, and that only a failed clip loses boosting on fallback.
3. Prove the count relation for arbitrary positive chunk lengths and frame
   totals under those assumptions. Enumerate at least four windows with
   independent failures. Counterexamples must catch accepting a missing
   center, trusting an unverified conversion, matching clips by length and
   returning before buffered updates drain. Keep playback, model accuracy
   and actual occurrence rates outside that proof.

If these checks fail, keep the safe plain-decoder fallback for the affected
clips and document its effect in the app and release notes.

## Ownership and cancellation rules from review

1. External cancellation permanently revokes the clip. Closing the
   manager's stream after a completed recognition does not revoke it.
   Do not cancel the successful counter. Join it on every exit and
   check both the caller's cancellation and the clip's state after
   the final update. Cover cancellation after the last update, including
   one that races the close.
2. Count only successful input writes during the open phase. Reject a
   concurrent or late feed, odd byte count, empty recording, failed
   conversion or allocation. Use bounded chunks for saved recordings
   and exact frame conversions. Refuse the whole clip on an input fault,
   even when the remaining length would give the same window count.
   Check the pinned stream buffering, Float32 fast copy, sample rate,
   chunk size and loop advancement against the actual dependency source.
3. Put the fallback decision on the individual DictationContext. After
   an unusable Parakeet live result, byte mismatch, timeout or count
   error, the saved master goes straight to plain recognition. No shared
   state keyed by length, and no effect on another session or a later
   manual Retry. A fresh request that used no live decoder keeps boosting.
