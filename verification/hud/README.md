# Recording display, controls and timers

Both apps draw a small status panel, called the pill, while recording.
These checks follow the state through the display decisions and the
actions attached to visible controls. The Mac probe renders SwiftUI
offscreen. The Windows probe compiles the WinUI handlers against real
Core code and simulated controls.

## The Mac Stop button can disappear

The [hands-free layout](../../docs/design/experience.md) puts Stop beside
the timer. Two paths replace that entire layout with a notice even though
the session is locked and still recording.

| Sequence | What appears | When Stop returns |
| --- | --- | --- |
| Start with a headset, start the engine, lock before its first buffer | Starting your headset's mic… | On first audio |
| Lock and then change the microphone | Device change message | When the three-second notice dismisses |
| Stay locked through the nine-minute warning | One minute left | When the three-second notice dismisses |

The [controller](../../macos/App/Sources/DictationController.swift)
selects a notice while waiting for a headset. The coaching subscription
also calls `showNotice` directly. A notice in
[PillView](../../macos/App/Sources/HUD/PillView.swift) has no Stop
button and does not expose interactive children. Both coaching cases
failed with and without a live preview. In all four, dismissal restored
the button and invoking its actual closure entered finalization. The
keyboard and menu are separate stop paths.

[controls.py](controls.py) explores 16 states and 48 transitions. A
shortest path to each source state plus each outgoing event is replayed
through the Swift state machine, controller and view. All 48 displayed
states and Stop affordances agreed with the model, including the two
states that violate the Stop rule. The shortest traces are `BRL` and
`ARLN`.

| Event | Meaning |
| --- | --- |
| A, B | Begin with an ordinary mic or a headset |
| R, H, L | Engine started, first headset audio, lock |
| N, D | Coaching notification, current dismissal |
| F, X, C | Finalize, click the displayed Stop button, cancel |
| T, I, U | Begin transcription, begin insertion, inserted |
| S | Slow processing timer fires |

The graph merges initial rest and dismissed terminal results. It
represents successful transcriptions, cancellation and one visible
notice. It assumes callbacks already reached the display in order.
Delayed callbacks are checked independently below.

## Undo can describe the wrong operation

The Mac button's accessibility label promises removal of the first word.
[EditLearningCoordinator.undo](../../macos/JotCore/Sources/Learning/EditLearningCoordinator.swift)
also handles existing entries and merged notices. For example, learning
the casing of an existing word and then selecting Undo turns that casing
rule off. The word stays in the Dictionary.

The test queues one, two or three distinct entries during recording,
then cancels to let the merged notice appear. Each entry is either new,
a casing update, a spelling update or both updates. It observes the
label built by SwiftUI, calls that button's action and records each
operation requested of the Dictionary. The operations matched all
84 expected sets. Only the single new entry matched the specific
one-word removal description. The other three single edits retained the
entry. The 80 batches affected additional entries that the action label
did not mention. This checks the label supplied to accessibility. It
does not measure what VoiceOver speaks when it combines surrounding text.

## Processing after three seconds

The [reliability guide](../../docs/design/product-reliability.md) and
the [Swift](../../macos/JotCore/Sources/TranscriptionClient/TimeoutPolicy.swift)
and [Windows](../../windows/src/WhisperJot.Core/Transcription/TimeoutPolicy.cs)
policies specify extra feedback after three seconds.

- **Mac.** The timer set the slow flag during finalization, transcription
  and insertion. SwiftUI built the additional text in all three empty
  preview cases. With a partial transcript, the alternate layout omitted
  it in all three. The model still pointed at the processing state.
- **Windows.** Four real coordinator sessions stayed in transcription
  for more than three seconds, combining held and locked recording
  with animations on and off. The message stayed at “Transcribing…”
  in all four. The [window](../../windows/src/WhisperJot.App/PillWindow.xaml.cs)
  selects the same message throughout processing.

## Elapsed time and motion

When Windows animations are off, a new meter level or state change
refreshes the timer. No independent clock updates it during a microphone
gap. The test delivers levels at 10 Hz, pauses for 1.1 seconds and then
delivers one more level. The pause is shorter than the two-second
[stall threshold](../reopen/README.md).

| Gap begins at | Held key, animations off | Hands-free, animations off |
| --- | --- | --- |
| 9 s | Timer still hidden after 10 s | Stays at 0:09 |
| 59 s | Stays at 0:59 | Stays at 0:59 |
| 119 s | Stays at 1:59 | Stays at 1:59 |
| 539 s | Updated by the cap warning | Updated by the cap warning |

The next level corrected all six stale displays. All eight animated
controls updated when their next frame ran. With continuing levels,
19,200 half-second checks passed, covering eight lock timings and both
animation settings. A separate 16 schedules checked resting taps,
ignored held-key taps, Stop, idle preferences, the next recording and
a cancelled dismissal. The probe treats a stopped
[dispatcher timer](https://learn.microsoft.com/en-us/windows/windows-app-sdk/api/winrt/microsoft.ui.dispatching.dispatcherqueuetimer)
as unable to fire.

### Conditional Mac risk from clock changes

The Mac uses wall-clock dates to measure elapsed time. All 1,201
half-second samples from zero through ten minutes formatted correctly
on a steady clock. At 30 seconds, shifting the clock by ±1, ±60 or
±120 seconds changed the display in every case. A sufficiently large
backward change yielded a negative duration. No system time was changed.
The experiment substitutes dates only inside the probe.

## Evidence and bounds

[mac.py](mac.py) compiles the real pill model, SwiftUI view, waveform,
design and motion tokens, diff and state machine. [HUD.swift](HUD.swift)
substitutes clocks, settings, hardware readiness, audio, storage and
learning dependencies around selected controller methods. It uses
[ImageRenderer](https://developer.apple.com/documentation/swiftui/imagerenderer)
and observes the constructed button closures, labels and conditional
text. It checks 32 listening layouts and 48 late deliveries from the
old elapsed, dismissal, slow and correction timers across six new
session stages and two idle preferences. All 48 left the later session
unchanged.

[Screens.swift](Screens.swift) exercises the Mac panel's screen selection
and placement with 432 scripted layouts. The cases combine four secondary
monitor positions, three work-area insets, three pointer positions,
three window locations and four window-list conditions. The probe retains
the [global-coordinate conversion](https://developer.apple.com/documentation/coregraphics/kcgwindowbounds)
and [visible frame](https://developer.apple.com/documentation/appkit/nsscreen/visibleframe)
calculation and substitutes the OS window list and screens.

[windows.py](windows.py) reads the [XAML](../../windows/src/WhisperJot.App/PillWindow.xaml)
and compiles the recording, rendering, meter, timer, motion and tap
handlers with the [test adapters](Windows.cs). The coordinator,
presenter, meter, spring functions and hands-free commands are production
code. The window, measurements, screen information, clock and compositor
are simulated. In 180 placements the settled rectangle stayed on the
initial monitor after focus moved. These cases use five scale factors,
nine origins, two motion settings and held or locked input.

[Z3](prove.py) checks 17 properties of duration formatting, refresh
bounds, placement and rounding, smoothing and Undo counts. Five controls
demonstrate a backward clock, missed refresh, omitted screen origin,
excessive smoothing gain and a retained Dictionary entry. The arithmetic
uses exact integers and reals, positive sizes, a work area large enough
for the overlay and finite meter gains in the unit interval. It does
not verify floating-point library implementations, physical screens,
actual window focus, accessibility services, WinUI rendering or event
delivery latency.

In a disposable copy, removing the slow timer's cancellation guard
changed 12 of 48 subsequent Mac sessions. The Windows tests detected
a timer reset at lock, a Stop handler that no longer finalized and a
bottom margin with the wrong sign.

## Reproduction

Run `./scripts/verify.sh`, or use the following commands at the root on
a Mac with the project toolchains. The model and native probes return
failure for the discrepancies above. The symbolic checks pass.

```bash
python3 verification/hud/controls.py
python3 -m verification.hud.mac
python3 -m verification.hud.windows
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.hud.prove
```
