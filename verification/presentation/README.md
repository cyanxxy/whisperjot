# Delivery messages and missing words

Two messages can leave the user with the wrong impression. Both apps can
report a successful copy after a refused clipboard write. Windows can also
lose a warning about missing words when another recording finishes. The
[Mac warning queue](../hud/README.md#mac-warning-order) now preserves it.

## A failed copy can look successful

Start with unrelated text on the clipboard, prevent direct insertion,
and have the clipboard refuse the fallback write. The app says to paste,
but the board does not contain the new words. The saved transcript is
still readable in History. This failure requires no competing user copy.

### Windows

The [clipboard adapter](../../windows/src/WhisperJot.Platform.Windows/Win32Clipboard.cs)
can report a failed write, including when another window keeps the
[clipboard open](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openclipboard).
[CopyOnlyAsync](../../windows/src/WhisperJot.Core/Insertion/ClipboardPaster.cs)
returns that failure. Both fallback sites in the
[insertion coordinator](../../windows/src/WhisperJot.Core/Insertion/InsertionCoordinator.cs)
ignore the Boolean and return the copied outcome.

The [Windows tests](../../windows/tests/WhisperJot.Core.Tests/Presentation/DeliveryVerificationTests.cs)
replay ten routes, with writes accepted or refused. They use the actual
session coordinator, insertion ladder, temporary History index, pill
presenter and sound selection. The OS devices and recognition service
are scripted.

| Route | Observed result |
| --- | --- |
| Direct typing, secure field | Both controls bypassed the clipboard. The secure case left the transcript in History. |
| Unknown focus, no foreground window, input blocked, shell surface, inspection exception | All five reported a copy even when the clipboard retained its previous value. |
| Partial typing, all delivery methods exhausted, workstation lock | The same three false copy reports. The partial typing case had already delivered two characters. |

All eight refused fallback cases stored a copied status, selected the
success cue and told the user to press Ctrl+V. All eight accepted fallback
cases left the complete transcript on the board. The false confirmation
can lead someone to paste their previous clipboard contents instead.

### Mac

[SystemPasteboard](../../macos/JotCore/Sources/InsertionEngine/PasteInserter.swift)
clears the board and calls
[writeObjects](https://developer.apple.com/documentation/appkit/nspasteboard/writeobjects(_:)).
The AppKit SDK header documents failure through its Boolean result.
Both adapter methods ignore that result. The promise overload returns
whether a data provider was registered on the item, which can succeed
before writing the item fails.

[mac.py](mac.py) compiles both adapter methods against a
[stand-in for the pasteboard](Board.swift). The four observations combine
direct or promised data with successful or refused writes. In the refused
cases the simulated board has zero items. Registration of the promised
string still returns true. The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/PresentationVerificationTests.swift)
check that assumption and reproduce the same refusal behind the shipping
paste and insertion code, then check the coordinator and History after
reindexing.

| Route | Result with writes refused |
| --- | --- |
| Direct insertion or secure field | The clipboard is untouched. |
| No posting permission or paste key refused | The status says copied even though the simulated board is empty. |
| Wait for a read | A paste is posted, the read times out, and writing the text again fails. The status says copied. |
| Fixed delay | A paste is posted and the status says inserted. The simulated recipient reads no words. |

All six successful-write controls matched the scripted destination. The
fixed-delay path ordinarily treats posting as best-effort delivery. This
case specifically fails before posting, when no pasteboard item was
written. The test assumes a refusal leaves no item after the clear. It
does not measure how often AppKit refuses a real write.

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
are detected. A separate eight-case relation checks the truth of a copy
claim under the two clipboard failure behaviors.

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
