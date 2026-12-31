# Paste Last, History Copy and search

The [Mac menu](../../macos/App/Sources/StatusItem/StatusItemController.swift)
offers Paste Last Transcript. [DictationController](../../macos/App/Sources/DictationController.swift)
takes the coordinator's last result when the user chooses the item.
Windows has a corresponding [Core buffer](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs).
The reviewed Windows UI has History Copy and no Paste Last command.

## Paste Last on Mac

The menu and optional shortcut in Settings → General call the same action.
The shortcut has no default binding. The [coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
resolves the last completed delivery by session ID and folder when the
action runs. A correction or successful retry replaces the words. Deleting
the row, replacing the folder with a different session or clearing History
leaves nothing to paste. The command never selects an earlier row.

When neither transcript write succeeds, the coordinator keeps the words
in memory while the folder exists. A subsequent repair takes precedence.
This fallback ends at quit. Regular tests exercise refused writes, repair,
deletion, folder reuse, manual delivery and the recording and quit guards.

The original snapshot retained stale words in 24 of the [96 histories](cases.py)
after editing, retrying or deleting the last transcript. The regression
checks cover four delivery routes, partial and complete results, changes
during insertion, cancellation and another recording. Windows still has
a Core-only snapshot.

The eight Mac edits during insertion first submit the obsolete key-down
snapshot and require a conflict. They then take the row that History
actually displays, save the correction and finish the insertion. The
rebuilt row must keep its raw transcript, partial status and correction
revision. Paste Last must choose the corrected words on every route.

## History Copy on Mac

Both Copy controls use the shared paste inserter and report a refusal
inline. The probe compiles the Copy and [pasteboard write paths](../../macos/JotCore/Sources/InsertionEngine/PasteInserter.swift)
with a simulated board. On a refusal after clearing, the adapter attempts
one restore only if the [change count](https://developer.apple.com/documentation/appkit/nspasteboard/changecount)
still matches its clear. A competing write wins. No restore is guaranteed
when the board refuses both writes. The initial check and clear are
separate AppKit operations. Private pasteboard tests cover pending restores
and exclusion of transient and concealed data.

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
  including an empty buffer, eight success/refusal cases and a competing
  copy. The task samples the target and resolves the transcript together.
  The probe checks the recorder and key-up binding in source. It does
  not register a global shortcut. The tests await that task without posting keyboard events.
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
- [Thirteen Z3 checks](prove.py) cover session identity and cache timing,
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
the .NET 10 SDK on the path. The Windows suite still exercises the snapshot mismatches.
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
