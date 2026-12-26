# Paste Last, History Copy and search

The [Mac menu](../../macos/App/Sources/StatusItem/StatusItemController.swift)
offers Paste Last Transcript. [DictationController](../../macos/App/Sources/DictationController.swift)
takes the coordinator's last result when the user chooses the item.
Windows has a corresponding [Core buffer](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs).
The reviewed Windows UI has History Copy and no Paste Last command.

## What should Paste Last mean?

Two checks use an explicit consistency assumption. Once an edit or a
successful Retry replaces the latest dictation, Paste Last should use that
version. Deleting that dictation should make it unavailable. Neither
check falls back to an older row. The menu label alone does not settle
whether the product intends a snapshot of the original dictation or the
current saved version. Delete All has an explicit instruction to clear
the buffer in both coordinators.

### The buffer can keep superseded words

Finish a dictation with displayed text `clean`. Save `fix` in History,
or let a successful manual Retry return `retry`. Rebuild the index and
check the row. History has the new wording. Both Core buffers still
contain `clean`, and the compiled Mac menu action sends that value to
the inserter. By contrast, a fix saved during insertion becomes the
last result on both platforms. This makes the selected text depend on
which side of insertion completion the user saved the fix.

### A single deletion leaves the text available

Delete that same row after insertion completes. Both stores remove the
recording folder and the row stays absent after reindexing. The buffers
still hold `clean`. The Mac command offers the deleted words for paste.
Deleting during insertion or clearing History after completion empties
the buffer. A clear during an active insertion spares that dictation,
which becomes available when it finishes.

[The scripts](cases.py) cover four insertion outcomes and complete or
partial transcripts. Eight scenarios each failed after a later correction,
successful retry and single-row deletion on each platform. The other
72 passed. They cover an unchanged result, a fix or deletion during
insertion, Delete All during or after insertion, another row being
deleted, cancellation of the next recording, a new completed dictation
and a failed retry. The tests inject insertion outcomes directly, including
the older frontmost-changed outcome. The Windows result is a buffer
observation only.

## History Copy can clear the existing Mac clipboard

Start with `original` on a simulated clipboard. The Mac
[History action](../../macos/App/Sources/Windows/HistoryWindow.swift)
calls clearContents before setString. If the second operation returns
false, the clipboard is empty and the action provides no failure
feedback. This occurred for all four synthetic values. All successful
writes transferred the requested text. Apple's
[setString reference](https://developer.apple.com/documentation/appkit/nspasteboard/setstring%28_%3Afortype%3A%29)
documents the Boolean result. The test substitutes both calls and does
not measure real clipboard contention.

The [Windows handler](../../windows/src/WhisperJot.App/Pages/HistoryPage.xaml.cs)
looked up the row by ID after a refresh, copied its edited text and
confirmed only a successful write. A simulated clipboard exception left
the previous value and triggered a warning. A missing row or a row with
no transcript caused no write.

## Windows can publish a stale search during the debounce interval

Show the results for `zeta`, then begin reading `alpha`. Type `beta`
before that read returns. If the older read finishes before the timer
starts the new search, the displayed row becomes `alpha`. Clicking Copy
on it transfers `alpha` while the box says `beta`. The final `beta`
results arrive correctly. The check allows previously displayed rows to
remain during the delay. It objects to an older read replacing those rows
after the new keystroke.

Four of 16 schedules produced this transient mismatch. The query options
were `beta`, a padded version of it, an empty query and one with no
results. In each case the old result could arrive before the keystroke,
between the keystroke and timer, between the timer and new result or
after the new result. The second order fails because the generation
counter increments in Refresh, after the delay.

## Evidence and bounds

- [The Mac probe](mac.py) compiles the menu method and History Copy
  against [recording adapters](Menu.swift). It observes 20 menu cases,
  including an empty buffer, and eight clipboard decisions. The method
  selects text at the click and samples the frontmost app when its task
  runs. The tests await that task without posting keyboard events.
- [Swift tests](../../macos/JotCore/Tests/JotCoreTests/RepasteVerificationTests.swift)
  pass the compiled menu's submission flag into the actual
  [insertion coordinator](../../macos/JotCore/Sources/InsertionEngine/InsertionCoordinator.swift).
  All 480 combinations of five accessibility replies, three focus states
  and five Boolean inputs posted no Return. Those inputs cover initial and
  later secure input, posting permission, keystroke success and the read
  mode. An accepting board simulates immediate consumption on a successful
  post. Separate [delivery checks](../presentation/README.md) cover
  refused writes during ordinary dictation.
- The [Swift coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
  and [Windows tests](../../windows/tests/WhisperJot.Core.Tests/Session/RepasteVerificationTests.cs)
  exercise real session completion, temporary History stores and manual
  retry with synthetic audio and replies. The tests perform the same
  buffer clear as the app after Delete All. They also query each store
  using all 84 strings of length one through three over `x`, percent,
  underscore and backslash. Each value appears in each of raw text,
  cleaned text and app name for 252 distinct rows. Limits 1, 5 and 500
  exercise ordering and clipping in 252 queries per store.
- [The portable Windows probe](../history/windows.py) compiles the search
  change, refresh, row lookup and Copy decisions with a [controlled
  timer and clipboard](HistoryCopy.cs). The test completes real store reads
  in selected orders. It does not measure OS clipboard or timer behavior.
- [Twelve Z3 checks](prove.py) cover session identity and cache timing,
  manual submission, delivery guards, the search generation and
  [SQLite LIKE escaping](https://sqlite.org/lang_expr.html#like).
  Five negative controls require stale deleted or edited words, an
  unintended Return, a stale publication and an unescaped underscore.
  The model assumes one change to the selected session at a time, atomic
  store operations, no generation wrap, and literal non-NUL search
  symbols. It does not establish arbitrary Unicode matching or rendering.

In a disposable copy, enabling submission for the Mac menu produced an
unexpected Return. Keeping the last text on Delete All failed the control
histories on both platforms. Copying Windows raw text after a correction
sent `raw` when the selected row showed `fixed`. Each probe detected the
corresponding change.

## Reproduction

Run `./scripts/verify.sh`, or run each of these commands from the root with
the .NET 10 SDK on the path. The native suites report the mismatches above.
The Windows UI probe also includes the existing History and Dictionary
checks.

```bash
export JOT_PASTE_COMMANDS="$(python3 verification/repaste/mac.py)"
export JOT_PASTE_CASES="$(python3 verification/repaste/cases.py)"
export JOT_SEARCH_CASES="$(python3 verification/repaste/cases.py search)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter RepasteVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*RepasteVerificationTests' --minimum-expected-tests 5)
python3 verification/history/windows.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.repaste.prove
```
