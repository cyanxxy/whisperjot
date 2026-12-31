# Mac 0.4 · Recognizing a first dictation

## P1 · Try It can miss a successful first hold

In 0.3.5, open Try It at 10.250 seconds and press the shortcut at
10.750. Let the words reach the practice box. While recording the
delivery receipt, [the coordinator](../../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
reads the saved metadata again to preserve any edits. The
[ISO-8601 writer](../../../macos/JotCore/Sources/HistoryStore/SessionMeta.swift)
drops fractional seconds, so the resulting History row starts at 10.000.
[Try It](../../../macos/App/Sources/Windows/OnboardingPractice.swift)
compares that value with the time the screen appeared and ignores the
row. The words appear but the success message and Continue never do.
The same comparison runs after Try Again. Selecting the newest row by
wall time also lets an unrelated or future-dated row mask the attempt.

## Required behavior

- Keep the practice tracker in JotCore. On appearance and Try Again,
  establish a fresh boundary for practice.
  Associate the next accepted dictation that starts in this app with
  its session UUID. Ignore a dictation already in flight at the boundary,
  even if it finishes later. A subsequent eligible start supersedes
  an unfinished attempt. Leaving the screen ends observation.
- Look up the matching receipt with `HistoryStore.record(id:)`. Remove
  the date comparisons in both Try It and `OnboardingPolicy.tryItOutcome`.
  Neither a wall-clock change
  nor reindexing, a retry of an older row or another app's dictation may
  select the result. No new persisted identifiers or history scan are
  needed. Do not retain practice text outside the existing view and History.
- Celebrate once, after both an inserted receipt and the matching words
  in the box, in either order. Preserve the existing raw and cleaned
  comparison, partial warning and actionable failures. Keep the existing
  delayed hint for an insertion whose words never appear. A stale hint
  must not change a newer attempt. Typing alone never establishes success.

## Deterministic checks

1. Run a whole scripted dictation with the times above through the
   coordinator, temporary metadata file, History index and insertion spy.
   Re-read the terminal row by UUID, check the exact field and require
   success. Repeat with a crossing into the next second and a backwards
   clock adjustment. Include a later-dated unrelated History row.
2. Exercise the practice decision and its UI binding with two session IDs,
   one reset, both receipt and field orders and a manually fired hint.
   Include a pre-existing session that finishes after entry, a different
   app, empty and mismatched words, failure, partial success, a recovered
   row, repeated notifications and a late hint after Try Again.
3. Enumerate the legal orders of two eligible starts and their receipts,
   a field update per start, one reset and one delayed hint. Include a
   receipt from a start before entry and a different-app start. Each recognized
   success must belong to the current eligible start and have both pieces
   of evidence. A valid pair eventually observed within an uninterrupted
   attempt must succeed. Require counterexamples for admitting a stale ID
   and for using a whole-second date as the freshness check.

The replay controls focus, field updates and notifications. It does not
establish real keyboard delivery or the timing of SwiftUI rendering.
