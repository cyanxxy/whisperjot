# History changes during transcription

A successful deletion should keep the row gone. A correction saved after
Retry started should remain the user's version. Both cores kept deleted
rows out of History in the tested schedules. The checks found four
problems with corrections, conflict handling and what users see. The
original reproductions follow the current Mac checks below.

## Mac 0.4 replay

The [History fixture](../../macos/JotCore/Tests/JotCoreTests/HistoryProtectionVerificationTests.swift)
starts Retry, holds back the pane refresh and confirms Discard All after
one row recovered and another arrived. Only the original unchanged
failure is removed. A second matrix changes the index and file separately.
It covers 16 outcomes, including a different folder, unreadable metadata
and a retry counter change that leaves the displayed selection intact.
Startup and silence discards exercise a refused move, a second refused
write and a new session that fails while the previous stop is pending.

The [sheet probe](mac.py) compiles the save, cancel and conflict actions
with the production [editor](../../macos/JotCore/Sources/HistoryStore/HistoryActions.swift).
A correction saved before refresh sees the current transcript. A second
replacement requires another confirmation. A draft equal to the latest
answer neither rewrites the row nor teaches the Dictionary. Explicitly
keeping the original words over a changed answer restores them without
learning. At each action the probe checks the conditions that hide
Done and Delete and block interactive dismissal during an edit.
The [same replay](Sheet.swift) compiles the main window's navigation
handler. An attached sheet stays on its original pane across eight
section and minimization combinations. Closing the sheet permits the
next navigation request. An isolated SwiftUI window on macOS 27.3.1
also reproduced removal of the sheet on a pane switch and preserved
the sheet with the guard enabled.
The native tests also check the v2 index upgrade,
raw-only changes, immediate second edits and restored spellings through
real files and SQLite. These schedules use explicit refresh events.

## A retry replaces a deliberate return to the original wording

1. Start a manual Retry on a row whose raw and displayed text are `old`.
2. While the request is in flight, save `fix`. Then edit the row again
   and save `old`. Each save changes the current text and succeeds.
3. Finish the earlier request with raw text `decoded` and cleaned text
   `replacement`. Both cores replace the user's final save and report a
   recovered transcript. Reindexing preserves the replacement. With
   “Never keep audio” selected, both remove the recording too.

[Swift correctedMeanwhile](../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift)
and [C# PersistUnlessCorrected](../../windows/src/WhisperJot.Core/History/HistoryStore.cs)
compare the final cleaned text to the value at request start. Restoring
the original value hides both accepted saves from this comparison. The
Windows correction lock serializes the check and write, but the value
still looks unchanged. The reference model tracks accepted saves by
revision. The Mac now stores it. The original Windows result still applies.

[The schedule generator](cases.py) places a start S and reply R among
zero, one or two ordered edits A and B. Ten orders, three replies and
two retention settings give 60 cases. The two failures are SABR with
a complete answer. The other 58 passed, including returning to the
original before a partial answer or offline failure. Both suites check
raw and displayed words against metadata after rebuilding the index,
and check whether the audio remains. The fixture starts with a complete
transcript, so a partial answer cannot improve it.

## A deleted row can still get a retry message

While a service request is pending, delete either that row or all
recordings. Let the service respond. Across **48 cases per core**, no
deleted folder or row came back. A late save failed, reindexing found no
row and no drain or recovery success notification fired. The cases cross
four sources (manual Retry with and without old text, automatic drain
and interrupted-session recovery), two delete actions and six replies.

In the 24 manual cases, both queues returned the dedicated deleted
outcome only eight times. The other sixteen outcomes split as follows.

| Old text | Reply | Returned outcome | Cases per core |
| --- | --- | --- | ---: |
| Yes | Partial answer, timeout or bad request | Failed, kept text | 6 |
| Yes | Offline | Offline | 2 |
| No | Timeout or bad request | Failed | 4 |
| Either | Authentication failure | Blocked | 4 |

For example, after a timeout with no original text, both apps direct the
user to a row that was deleted. After a partial answer with original
text, the Mac says the original text is unchanged. The test compares
queue outcomes. The effect of those outcomes comes from reading
[retryNotice](../../macos/App/Sources/DictationController.swift) and
[OnRetry](../../windows/src/WhisperJot.App/Pages/HistoryPage.xaml.cs).
The blocked outcome concerns the account, so it need not make a false
statement about a row. The count of sixteen describes departures from
the queues' deleted outcome contract.

## Mac History correction after a refused write

The original Mac sheet published `my fix` and reused it for the next edit
even when the metadata file still contained `old`. The save callback now
returns the store result. On refusal the editor keeps the draft for another
attempt. Cancelling shows the last saved words. Only a successful write
publishes the local correction and reaches learning.

[The extractor](mac.py) compiles the controller callback, save action,
displayed text and editing rules in a [minimal sheet](Sheet.swift).
It checks 24 combinations of success or refusal, replacement of the row
during editing and six drafts. It also checks a successful retry, cancellation
and a later refresh. [Correction.lean](../reliability/Correction.lean) proves
the save decisions for abstract text values. The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/DeletionVerificationTests.swift)
compare the display and next draft with a reindexed History store after
making only the synthetic metadata file immutable for the refused save.

## Windows can overwrite a new retry without confirmation

The [History editor](../../windows/src/WhisperJot.App/Pages/HistoryPage.xaml.cs)
checks for a conflict on one worker and schedules the save on another.
If the retry finishes between those operations, no confirmation appears.
The final text is `fix` and learning runs once, even with a scripted user
who would have declined the overwrite. When the retry finishes before
the conflict read, both accepting and declining work as expected.

[The Windows probe](../history/windows.py) checks the XAML binding and
compiles the production save path from the draft trim through the success
message. [Editor.cs](Editor.cs) supplies the draft, a confirmation response,
a learning observer and a scheduling point before the second worker.
The retry uses the real queue and store. Both between-worker schedules
failed. Both before-read schedules, an ordinary save and deletion before
the write passed. A modal dialog, rendering and actual user interaction
are outside this test.

## Interruption and proof bounds

Both native suites create four indexed folders (completed, queued,
cancelled and failed) plus a separate active recording. Each of the 16
subsets of the four folders is moved out of the scan root before any row
is deleted. A new store reopens the same database, sweeps leftovers and
reconciles survivors. A further Delete All spares the active recording.
[The C# tests](../../windows/tests/WhisperJot.Core.Tests/History/DeletionVerificationTests.cs)
run on the portable Core. These are simulated interruptions between
folder moves and database cleanup, without terminating the OS process.

[The writer model](writer.py) checks five legal orders of one late Windows
index transaction and one deletion, with 30 restart cuts. The folder
move can occur while the transaction holds the writer. Letting deletion
take the writer between the folder check and the upsert produces a ghost
row in one order. [The Z3 checks](prove.py) cover 22 obligations for
folder membership, callback publication, the distinction between changed
text and newer saves, purge eligibility, confirmation and displayed
state. Twelve negative controls require concrete witnesses, including stale
bulk selections, an intervening replacement and three refused safeguards
after a discard. They also cover missing-index cleanup and a linked
removal directory.

The model assumes atomic folder moves, a single canonical folder for each
row, readable metadata, successful index operations and no reuse of session
IDs. The native upload fixtures perform the competing action inside the
scripted response, after request construction and before its result is
returned. They do not model simultaneous file writes or transaction
failures, arbitrary filesystem behavior, concurrent retention sweeps,
multiple controllers, OS suspension or every UI scheduling order.

In a disposable copy, the retry guards compared raw text and the
deletion exclusion pointed at the audio file instead of the active
folder. Both suites detected a lost single correction and the deletion
of active audio. These faults are separate from the four findings above.

## Reproduction

Run `./scripts/verify.sh`, or run these focused commands from the root with
the .NET 10 SDK on the path. The Mac regression cases also run in
`./scripts/verify-dictation.sh`. The Windows probe also runs the
existing History list and Dictionary file tests.

```bash
python3 verification/deletion/writer.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.deletion.prove
export JOT_EDIT_CASES="$(python3 verification/deletion/cases.py)"
export JOT_FIX_DISPLAY="$(python3 verification/deletion/mac.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'DeletionVerificationTests|HistoryProtectionVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*DeletionVerificationTests' --minimum-expected-tests 4)
python3 verification/history/windows.py
```
