# Mac 0.4 History and recording recovery

These are release blockers found in the 0.3.5 source. The [privacy
promise](../../PRIVACY.md) and [failure matrix](../product-reliability.md)
apply across process restarts. The checks use synthetic recordings,
temporary directories and scripted services.

## H1. A failed manual Retry can authorize a cloud upload

After metadata loss, [salvage](../../../macos/JotCore/Sources/HistoryStore/SessionMeta.swift)
creates a manual-only row with no provider. Choose Parakeet, press Retry
and let the local model fail. [RetryQueue](../../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift)
stores `local_model` and leaves the provider empty. Select Gemini and
trigger a drain. The legacy provider rule now admits the recording to
Gemini without a second click.

**Acceptance.** Retry on a cancelled recording, a salvaged
`meta_unreadable` row, a `manual_retry` failure, a [disputed
speech](disputed-speech.md) row marked `no_speech` or a `recovered` interruption
authorizes one attempt. On failure, preserve its status, code, destination,
attempt count, dates, audio and any existing text. Feedback must tell the
user when another explicit attempt is required. A successful answer records
the chosen destination. An ordinary queued row keeps its automatic retry
policy and a failed switch keeps the original routing. Genuine legacy rows
retain their current provider rule. A manual-only failure gets its own
“Retry failed. Try again in History.” notice, including offline, account
and configuration errors. Suppress automatic queue and account notices
for this request. If the file cannot be read, report unavailable details
without claiming the audio is gone.

This changes the Mac expectation that a rejected key converts an older
interruption to automatic work. Windows already preserves that choice in
[ProcessManualAsync](../../../windows/src/WhisperJot.Core/History/RetryQueue.cs).

**Checks.** Cross the five manual-only states with offline, timeout, local
model, authentication, daily and transient quota, dated retry, account
action and model failures. Reopen the store and run all four drain
triggers. Observe exactly one explicit request and zero background ones.
Include a real missing-file salvage, a local-to-cloud switch, a successful
manual request and an ordinary offline row that must still drain. Model the
invariant that no sequence of automatic triggers can consume a failed
one-time request. Update the HUD replay and Lean retry promise together.
Remove the manual-only guard as a negative control.

## H2. Rebuilding History can erase the only saved transcript

Refuse file replacement after the coordinator saves `recorded`. The app
can still [index the answer](../../../macos/App/Sources/DictationController.swift)
in SQLite. Quit during insertion or after the receipt, without editing the
row. [Reindex](../../../macos/JotCore/Sources/HistoryStore/HistoryStore.swift)
replaces the indexed words with the empty file values.
[Recovery](../../../macos/JotCore/Sources/HistoryStore/RecoveryScanner.swift)
can send the audio again or leave the user with no text.

**Acceptance.** When a readable interrupted file has no transcript, use
indexed words only for the same UUID and canonical folder. Preserve raw and
cleaned words, the partial marker and any completed delivery receipt with
its latency. Reindex repairs the file. The scanner applies Never Keep to
repaired receipts and settles an unconfirmed delivery as History-only
recovery. Preserve the file’s destination and recovery permissions.
Skip all live in-flight files and their index rows. An existing file
transcript or a newer correction wins. Never transfer text between
folders, resurrect deleted rows or use index data as permission to send
audio.

A partial answer to a manual Retry cannot replace complete words.
This includes older rows that store only the cleaned transcript. Keep
the original text and recording if the second answer stops early.

If repair fails, both the scanner and queue must consult the matching
index and retain its text and audio without an automatic request.
Retry repair on a later scan. Never Keep may remove a complete recording
only after the matching words are durable. It must retain partial audio.
Unreadable or future metadata stays untouched even if the newer schema
decodes. Missing or corrupt metadata follows the existing manual-only
salvage path. Corrections and both kinds of retry recheck identity,
readability and version at commit, including after a failed request.

**Checks.** Extend the [process-exit replay](../../../verification/durability/README.md)
with an unedited refusal during insertion and after a receipt. Cross both
cuts with complete and partial answers, Never Keep and Forever, original
and changed services. Check both stores and CAF bytes through two scans
and a launch drain with zero new requests. Exercise a second refused repair,
later success, all four delivery receipts, mismatched UUID or folder,
newer correction, deletion and unreadable or future metadata separately.
Retry an older cleaned-only record with an incomplete response. After
rebuilding the index, the original text and recording must remain.
Record separate file and index text in the exit fixture. Model the
precedence rule and prove that repeated reconciliation cannot
erase matching words or authorize a send. A blind file-to-index overwrite
must fail the replay.

**Limit.** Suppressing a duplicate request requires a surviving answer
in the file or its matching index. If neither copy lands, another launch
may retry the saved audio. The tests do not guarantee exactly-once
delivery to a real service.

## H3. A discarded clip can return as a crash recovery

After a sub-400 ms clip is saved as `recorded`, the
[coordinator](../../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
discards it by recursively deleting the folder. If deletion fails or is
interrupted, the folder can retain its original automatic recovery permit.
Relaunch may transcribe audio the app said it had discarded.

**Acceptance.** Use the same move to `removed` for all discard paths
including failed startup, zero frames, short clips with gaps, silence
and short cancellation. Protect the file before publishing the discard.
Esc still marks cancellation before waiting for a measured duration.
If the move fails, write a hidden `silent` row marked `discarded`.
Never index it, even for long clips. Retry both moved and marked
recordings on launch even if SQLite cannot open. If both
move and metadata replacement fail, truncate the pre-created recovery
permit. This ambiguous `cancel_pending` fallback must stay manual-only
because it cannot be distinguished from an interrupted Esc. Keep existing
manual recovery of long cancellations. If a new session cannot create
its directory while an older cancellation drains, leave that older
recording to its own stop. Log failed cleanup without audio,
transcripts or credentials.

**Checks.** Exercise a short clip, 12 seconds of detected silence and a
short cancellation. Block the move alone, block the move and file
replacement together, and interrupt cleanup after a successful move.
Refuse a new session during a 12-second cancellation. Reopen twice,
drain and assert zero requests. Repeat cleanup without an index.
Verify cleanup after access returns and control with an ordinary
interrupted recording that must recover. Model the three independent ways
to prevent recovery and require a counterexample when all fail. This
assumes a completed move, marker or permit change survives process exit.
It makes no guarantee after simultaneous refusal of all three or power loss.
