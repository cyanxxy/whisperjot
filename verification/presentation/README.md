# Delivery messages and missing words

Both apps now check the clipboard write before announcing a copy. A
separate problem remains on Windows when a background result competes
with a warning about missing words.

## A failed copy can look successful

The original clipboard fallback could tell the user to paste unrelated
text after a refused write. The checks now exercise actual decisions
from the following implementations.

- [Windows delivery tests](../../windows/tests/WhisperJot.Core.Tests/Presentation/DeliveryVerificationTests.cs)
  exercise ten routes with accepted and refused writes, including partial
  typing. They check the board, History, pill and sound together. The
  [adapter tests](../typing/ClipboardTests.cs) cover changes during reads,
  competing copies, a busy clipboard after writing and rollback on refusal.
- [Mac adapter probe](mac.py) compiles both write methods against a
  [stand-in pasteboard](Board.swift). The probe reports the return value
  from each method and the number of items on the board, including when
  registration of a promised string succeeds but the write fails.
  [Swift tests](../../macos/JotCore/Tests/JotCoreTests/PresentationVerificationTests.swift)
  also check the session outcome and the row after reindexing.

## A background result can erase the warning

[Requirements F25 and F26](../../docs/design/product-reliability.md) call
for a warning when a model stops early or a microphone drops out. A queued
recording can finish while the current dictation's result is still visible.

1. Complete a dictation with missing words. Hold the warning while the
   terminal result occupies the pill.
2. Finish one queued dictation before the visible result dismisses.
3. Dismiss the result. The user sees the queued dictation announcement.
   Two more dismissals do not produce the missing-words warning.

The [Mac controller](../../macos/App/Sources/DictationController.swift)
originally used a single pending notice. The
[Windows holder](../../windows/src/WhisperJot.Core/Presentation/BackgroundNotices.cs)
explicitly gives the newest notice priority. That policy conflicts with
the warning requirement when the newer message concerns another recording.
This finding concerns the warning. It does not imply deletion of the
recording.

The [Swift driver](Pill.swift) compiles the outcome, missing-words,
drain and deferred-display decisions. The [Windows probe](windows.py)
compiles the [WinUI pill's](../../windows/src/WhisperJot.App/PillWindow.xaml.cs)
event handlers, held-notice decision at rest and state-change filter
with a [controlled dispatcher and renderer](PillTests.cs). Each uses
two loss reasons, three outcomes (inserted, copied or held for a secure
field), and either no competing completion or one successful drain.
All six isolated cases per platform displayed the warning once. All
six competing cases per platform originally lost it. The initial result
remained visible until dismissed. With the Mac fix, all twelve Mac cases
display the warning once. Each competing case then displays the queued
result. Windows still loses the warning in the six competing cases.

The [recording display checks](../hud/README.md) follow timers and Stop
actions into the SwiftUI view and the Windows window code. They also
compare the Mac Undo button label with the operations it requests.

## Formal scope and controls

[check.py](check.py) explores 55 states and 292 edges of a single-slot
notice model. It starts with a visible result and allows repeated
background offers, successes and dismissals, with at most one warning.
An outstanding warning must either be visible or remain pending. The
shortest violation is a warning followed by a drain. Giving the warning
priority eliminates that violation in this model. Two mutations check
that covering a result and retaining a stale Windows service warning
are detected. The clipboard check reads the four observations from the
compiled Mac probe. A disposable version that always returned success
for direct writes failed the refused-write check. The native suites
check each platform's copy notices.

The implementation checks also cover the following.

- On Mac, 24 setup combinations check permission priority and whether the
  key-presence callback is evaluated. All 28 session states are combined
  with six setup conditions and four service-error contexts for 672 menu
  checks.
- Windows covers 2,016 pill and tray combinations across all 28 states,
  nine providers, readiness, silence reason and hint presence. It checks
  2,352 cue decisions across all state pairs, one tick below, at and one
  tick above the half-second cancellation threshold.
- The WinUI probe checks 64 combinations of visibility, hiding, resting,
  session activity, notice type and subsequent success. It also checks
  zero through 20 repeated meter notifications in each of two consecutive
  silent sessions.

The tests substitute for rendering, timers, audio output, the receiving
app and the OS clipboard. They exercise selected callback orders and
assume a working History store. A displayed message means the app selected
it for rendering. The tests do not establish that the user saw or heard
it. No keyboard events, real clipboard writes or sounds are produced.

## Reproduction

Run `./scripts/verify.sh` or run these commands individually from the
repository root. The reported failure cases currently exit unsuccessfully.

```bash
export JOT_PILL_CASES="$(python3 verification/presentation/mac.py)"
python3 verification/presentation/check.py
python3 verification/presentation/windows.py
JOT_VERIFY=1 ./macos/scripts/test.sh --filter PresentationVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*DeliveryVerificationTests' --minimum-expected-tests 3)
```
