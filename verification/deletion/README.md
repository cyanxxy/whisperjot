# History changes during transcription

A successful deletion should keep the row gone. A correction saved after
Retry started should remain the user's version. Both cores kept deleted
rows out of History in the tested schedules. The checks found four
problems with corrections, conflict handling and what users see.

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
revision. Neither app currently stores that revision.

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

## Mac displays a correction that failed to save

Open a row containing `old` and save `my fix` while the temporary
metadata file refuses replacement. The store returns false and keeps
`old` after reindexing. The controller reports the failure. The detail
sheet still shows `my fix` and starts the next draft with those words.

[The extractor](mac.py) compiles the save action, displayed text and
editing rules from [HistoryWindow](../../macos/App/Sources/Windows/HistoryWindow.swift)
in a [minimal sheet](Sheet.swift). The sheet sets its local text before
invoking a callback with no return value. The probe sends the record
change on success only. A successful save, empty input, whitespace and
unchanged input are controls. The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/DeletionVerificationTests.swift)
compare those results with the actual History store, including making
only the synthetic metadata file immutable for the refused save.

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
row in one order. [The Z3 checks](prove.py) cover 13 obligations for
folder membership, callback publication, the distinction between changed
text and newer saves, purge eligibility, confirmation and displayed
state. Six negative controls require concrete witnesses.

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
the .NET 10 SDK on the path. The native tests and portable editor probe
currently report the issues above. The Windows probe also runs the
existing History list and Dictionary file tests.

```bash
python3 verification/deletion/writer.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.deletion.prove
export JOT_EDIT_CASES="$(python3 verification/deletion/cases.py)"
export JOT_FIX_DISPLAY="$(python3 verification/deletion/mac.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter DeletionVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*DeletionVerificationTests' --minimum-expected-tests 4)
python3 verification/history/windows.py
```
