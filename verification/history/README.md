# History actions and list refresh

Two things can make a History row misleading. Retry can remain available
after the recording has been deleted, and the status can promise an
automatic retry that the queue will never make under the current selection.
The replays also check that the correct row stays attached to an action
when the list changes.

[The recovery checks](../reconciliation/README.md) address the case
where several History rows refer to the same folder and a queued
request outlives the metadata it was selected for.

[The playback and cached-action checks](../playback/README.md) cover
Mac playback while retention runs and Windows Copy, Delete and Retry
during an asynchronous refresh.

## Retry without a recording

1. Save a complete transcript and its recording. Select Never keep audio
   or let the recording pass the one-day retention limit.
2. Run the retention sweep and rebuild History. The transcript survives.
   The Mac context menu and detail sheet still offer Retry Transcription.
   The Windows Retry button is enabled.
3. Invoke Retry. Both queues check for a recording before contacting the
   service. The queue reports that the audio is gone. It preserves the
   existing text but cannot transcribe anything.

The [Mac pane](../../macos/App/Sources/Windows/HistoryWindow.swift) has an
audio-or-text check on its attention list. Its timeline menu and detail
sheet declare unconditional Retry buttons. The
[Windows presenter](../../windows/src/WhisperJot.Core/Presentation/HistoryRowPresenter.cs)
normally accepts either audio or raw words. Both
[Swift](../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift) and
[C#](../../windows/src/WhisperJot.Core/History/RetryQueue.cs) manual Retry
paths require audio. The tests take a fresh view after the sweep, so the
mismatch does not depend on a stale screen or a concurrent deletion.

Each core exercises five stored statuses with five retention cases each.
The statuses are inserted, copied, awaiting paste, held for a secure field
and recovered. The clocks use whole seconds so the one-day boundary can
be represented in the Mac metadata.

| Policy | Age | Audio after sweep | Manual call |
| --- | --- | --- | --- |
| Never | 60 seconds | Removed | Zero requests, text kept |
| Forever | Two days | Kept | One request |
| One day | 86,399 seconds | Kept | One request |
| One day | 86,400 seconds | Kept | One request |
| One day | 86,401 seconds | Removed | Zero requests, text kept |

Every removed case offered Retry on both platforms. A 26th case has a
failed row with neither audio nor words. The Mac attention list hides
Retry but the detail sheet still offers it. Windows disables it. This
gives 11 problematic cases on Mac and 10 on Windows. Some stored statuses
can come from older app versions. An ordinary inserted row suffices to
reproduce the issue today.

## When automatic retry will not happen

Select Gemini. Start with a queued row, available audio and no transcript.
The tests run each combination below independently under all four triggers,
launch, network restoration, a key change and a transcription configuration
change. They then try manual Retry on every skipped row.

| Recording | Automatic requests per trigger | What the row says |
| --- | ---: | --- |
| Offline, original service Gemini | 1 | Automatic retry is consistent with the queue. |
| Offline, no stored provider | 1 | Legacy recordings use the current selection. |
| Offline, original service OpenAI | 0 | Both lists explain the service mismatch. The Mac detail sheet still says the row retries automatically. |
| Offline, unrecognized provider ID | 0 | Mac says it is waiting for network and promises automatic retry in details. Windows says it retries automatically. |
| Older recovered interruption, any of the four provider cases | 0 | Both lists call for manual Retry. The Mac detail sheet says it retries automatically. |

The stores exclude older interruptions tagged `recovered` from the automatic
query. For offline rows the queue first checks whether the saved provider
matches the current selection. Missing and unrecognized provider IDs have
different semantics. No unrecognized ID reached an engine automatically.
A known different provider can become eligible if the user switches back.
An explicit manual retry used Gemini once in each of the 24 skipped cases
per platform. The status discrepancy concerns what the UI tells the user.

## List correspondence

[prove.py](prove.py) checks 22 obligations with Z3. Five negative controls
require witnesses for an unclamped destination, an adjacent row left in
place, an ignored edit, a stale search result and a statistics update
published before its generation check.

The [RowSync](../../windows/src/WhisperJot.Core/Presentation/RowSync.cs)
argument assumes distinct stable IDs in both lists, a fixed target, no
reentrant mutations and a comparison that recognizes the same displayed
content and actions. Rename each target ID by its final index.

1. Backward deletion removes IDs absent from the target without changing
   the order of the rest. The retained IDs form a subset of the target.
2. Before iteration `i`, the first `i` rows match the target. Each remaining
   rank is at least `i`. A missing target ID can be inserted at `i`.
3. If the desired row is immediately after `i`, the displaced row has a
   strictly greater target rank. Clamping that rank to the last existing
   index still moves the displaced row right, bringing the desired row to
   `i`. All other found rows move directly into place.
4. The index transformation is invertible, preserves the finished prefix
   and leaves other IDs distinct. Replacing changed content finishes this
   row. The number of unfinished target positions decreases by one.
   When the target is exhausted, no extra row can remain.

The proof uses mathematical indices for arbitrary finite lengths. The
subset and unique-ID assumptions supply the rank bounds. Separate formulas
check the refresh generation and closure guards, assuming no counter wrap
and no reentrant publication between the row and statistics updates. They
do not assert that the two database reads use a single transaction.

The [native list test](../../windows/tests/WhisperJot.Core.Tests/Presentation/RowSyncVerificationTests.cs)
checks every pair of ordered subsets of five IDs, including two differing
only in case. Each common ID may have changed or stayed the same. Across
1,317,161 cases it checks the exact object at each final position and
rejects duplicate IDs or a collection reset during any notification.

## Bindings and limits

- [mac.py](mac.py) extracts the production status functions and attention
  condition into [a Swift driver](HistoryProbe.swift) with simulated file
  and preference inputs. It checks the source shape of the two unconditional
  buttons. [XCTest](../../macos/JotCore/Tests/JotCoreTests/HistoryActionVerificationTests.swift)
  compares those decisions with temporary History stores and the real queue.
- [windows.py](windows.py) compiles both WinUI row types with stand-ins for
  visibility, one resource and controls. It checks the XAML bindings and
  extracts the refresh and row lookup code from
  [History](../../windows/src/WhisperJot.App/Pages/HistoryPage.xaml.cs) and
  [Dictionary](../../windows/src/WhisperJot.App/Pages/DictionaryPage.xaml.cs).
  [The tests](RowTests.cs) control the completion of three reads in all six
  orders, with two search modes and four closing points. They also follow
  action IDs across service changes, insertions, edits, stars and deletions.
  The same project exercises [the Dictionary file handlers](../portability/README.md)
  with in-memory picker and file substitutes. It also checks
  [History edits during Retry](../deletion/README.md) with a scheduling
  point between the conflict read and the write. It exercises
  [Copy and search](../repaste/README.md) with a controlled timer and
  [Delete All feedback](../evidence/README.md) with temporary learning files.
- The recording files are temporary sentinels. Scripted transcription
  checks routing and call counts. Neither test runs a real provider, opens
  a window or exercises OS rendering, keyboard navigation or accessibility.
  The original list schedules start at refresh invocation. The separate
  Copy checks include keystrokes before the timer fires.

## Reproduction

Run `./scripts/verify.sh`, or run each of these commands from the root.
The model and exhaustive list test should pass. The History action tests
report the mismatches above. The Windows probe also reports the refused
Dictionary write that still shows a successful import and the two
conflict checks missed by the History editor. It also reproduces a stale
search publication during the debounce interval and retained learning
evidence after a confirmed wipe.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.history.prove
export JOT_HISTORY_RULES="$(python3 verification/history/mac.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter HistoryActionVerificationTests
python3 verification/history/windows.py
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*RowSyncVerificationTests' --minimum-expected-tests 1)
```
