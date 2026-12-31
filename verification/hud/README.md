# Recording display, controls and timers

Both apps draw a small status panel, called the pill, while recording.
These checks follow the state through the display decisions and the
actions attached to visible controls. The Mac probe renders SwiftUI
offscreen. The Windows probe compiles the WinUI handlers against real
Core code and simulated controls.

## Lean proofs

The [session proofs](../session/README.md#connecting-the-recording-pill)
connect these controls to the shared dictation state machine.

[Pill.lean](lean/Pill.lean) describes the recording controls independently
of the Python model. Its four theorems cover accepted event histories of
any finite length. For example, lock a headset session before its first
audio arrives. The startup notice must offer Stop. After audio arrives,
the listening frame must still offer Stop. The same holds after any number
of coaching notices and dismissals.

- `controlsFollowHistory` proves by induction that Stop and “Still
  working…” agree with the history of events. The specification reads
  the events without inspecting the stored overlay or preview.
- `stopAction` checks that the display and the accepted Stop action agree.
  `handsFreeStop` connects this to the history. After locking, until
  release, cancellation or Stop, a click starts finalization. A second
  click in that state is outside the model.
- `slowFeedback` checks each processing stage and preview. Delivering the
  slow timer preserves the preview, shows the message and disables a
  second delivery. The model assumes the timer callback runs.

[Warnings.lean](lean/Warnings.lean) proves five properties about the
warning queue. `distinctWarnings` preserves uniqueness. `warningOrder`
proves that the first *k* queued reasons are served in order at the first
*k* opportunities, up to the number initially waiting. New offers cannot
jump ahead. `warningProgress` applies this result to the entire initial
queue. These proofs allow arbitrarily many kinds of warning.
`atMostTwo` and `warningWithinTwo` specialize the result to incomplete
transcripts and microphone gaps. Starting with a duplicate-free queue,
an offered reason appears by the second eligible dismissal or cancellation,
even if it was already waiting. An opportunity counts when a frame is
selected. There is no guarantee of a delay in seconds or of user attention.

### Connection to SwiftUI

[check_lean.py](check_lean.py) supplies closed equalities to the Lean
kernel using the same graphs that drive the SwiftUI probe. It checks all
29 displays and all 29 × 18 state and event pairs against the Lean
transition function. Of these, 145 have a successor and 377 are excluded
from the model. Only the accepted transitions are replayed in Swift.
The probe compares the session stage and headset wait as well as the
display, preview and controls on both sides of each edge.

For each of the 499 [notice transitions](notices.py), Lean checks the
pending queue and newly selected warning, if any. This projection omits
the other toast text and timing. The 998 offscreen replays check both
idle settings. The Python translation and Swift extraction remain trusted.
These replays do not establish Swift equivalence over arbitrary histories.

In disposable copies the checks rejected hiding Stop during a notice,
clearing slow feedback at transcription, reversing the queue, duplicating
or dropping an offer, leaving a proof unfinished and substituting an
unproved axiom. Changing headset startup to ordinary startup preserved
the four control theorems but failed the comparison at three edges.

### Running Lean

Install [Elan](https://lean-lang.org/install/) or put Lean 4.37.1 on
`PATH`. The checker also looks in Elan's default bin directory. Elan
downloads the [pinned toolchain](../lean-toolchain) on first use.
From the repository root, run `python3 -m verification.hud.check_lean`.
This needs Python and Lean only. It also runs inside `./scripts/verify.sh`.

The checker treats warnings as errors and audits `#print axioms` for the
nine named theorems. Only Lean's standard `propext`, `Classical.choice`
and `Quot.sound` are permitted. A missing theorem, unexpected axiom or
failed equality fails the check. No Mathlib or generated project is needed.

## Mac feedback without shortcut access

The [offscreen replay](HUD.swift) also substitutes a panel visibility
spy for AppKit. With both idle-dot settings it checks an inactive launch,
a failed History save, an error, a learned term with Undo, a background
recovery notice, late launch replay, permission loss, an idle preference
change, dismissal and a later hands-free Stop. The 34 state and visibility checks run the
controller's actual display decisions. They do not prove that the window
server orders the panel correctly on a user's screen.

## Mac warning order

A warning about a partial transcript or a microphone gap must reach the
pill even if a background recording finishes first. The [controller](../../macos/App/Sources/DictationController.swift)
keeps distinct pending warnings in arrival order. Repeated offers of the
same reason coalesce only while it waits. Warnings precede learned-word
toasts and the most recent background notice. Starting a new dictation
takes over the display immediately and preserves the pending warnings.

### State space

[notices.py](notices.py) explores 105 reachable states and 499 edges to
a fixed point. Each state holds a visible frame, an ordered sequence of
missing-words reasons, and flags for pending learning and background
work. The alphabet permits arbitrarily many sessions. Checks on each
edge track which reasons are owed, which can disappear and which frame
has priority. A warning counts as displayed as soon as its frame is
selected, even if a new dictation immediately interrupts it.

| Event | Model action |
| --- | --- |
| B, C | Begin a locked recording, cancel it |
| F | Finalize and advance to insertion |
| P, M, G | Successful insertion with complete words, a partial answer or a microphone gap |
| p, m, g, H | The same outcomes with a correction hold, then expiration of the hold |
| N, L | Offer a queued result or a learned-word toast |
| D | Dismiss the visible result, warning or toast |

### Proof and implementation checks

[Six Z3 obligations](prove.py) project every edge onto each reason's
position. Zero means absent, one means next, two means second. For each
reason, the number of distinct admissions minus displays equals one
when pending and zero otherwise. The proof checks the empty base case
and the inductive step with unbounded integer counters. Queue positions
are bounded by two. Steps between display opportunities preserve a
waiting reason's position. A dismissal or cancellation advances the queue
by one and displays the head. Composing two such steps proves that a
pending reason is shown exactly once within two opportunities. The proof
requires those opportunities to occur. It gives no deadline in seconds.
Three negative controls check loss, priority inversion and double counting.

[The Swift replay](HUD.swift) takes a shortest path to each source state,
checks the visible frame and pending slots before and after the edge,
then finishes outstanding work without new offers. It compares the
visible sequence through rest, including notice text and the accessibility
description. Each trace runs with the idle dot enabled and disabled.
All 998 passed after the fix. The original single slot disagreed on 732
visible sequences. Checking the pending slots too caught four additional
mismatches. These counts include lost background notices as well as lost
warnings. In disposable builds, removing the newest
warning first broke 416 traces, clearing warnings on a background result
broke 144, and allowing duplicate pending reasons broke 96.

The replay uses the real pill view, extracted controller methods and
scripted clocks. It fires old timers again when another recording starts.
It models ordered owner-thread callbacks and a steady clock, one background
message and one representative learned term. It groups recording startup
and the steps from finalize to insertion. Reentrant callbacks, arbitrary
animation timing, interruptions before the first physical display,
text clipping, actual VoiceOver speech and user attention remain open.

## Mac Stop button regression

The [hands-free layout](../../docs/design/experience.md) puts Stop beside
the timer. Two paths originally replaced that entire layout with a notice even though
the session is locked and still recording.

| Sequence | What appears | When Stop returns |
| --- | --- | --- |
| Start with a headset, start the engine, lock before its first buffer | Starting your headset's mic… | On first audio |
| Lock and then change the microphone | Device change message | When the three-second notice dismisses |
| Stay locked through the nine-minute warning | One minute left | When the three-second notice dismisses |

The controller now keeps the locked flag on a notice. The
[SwiftUI pill](../../macos/App/Sources/HUD/PillView.swift) uses that flag
to expose an interactive Stop button. The headset case and all four
coaching cases with and without a preview now pass.

## Mac processing and controls

[controls.py](controls.py) explores 29 states and 145 transitions to a
fixed point. A shortest path to each source state plus each outgoing
event is replayed through the Swift state machine, controller and view.
All 145 replays matched on both sides of the transition. The probe checks
Stop, the processing label, the presence of the slow message and which
preview SwiftUI constructs. It checks timer identity across processing
stages and delivers a cancelled callback again at each modeled exit.

| Event | Meaning |
| --- | --- |
| A, B | Begin with an ordinary mic or a headset |
| R, H, L | Engine started, first headset audio, lock |
| N, D | Coaching notification, current dismissal |
| F, X, C | Finalize, click the displayed Stop button, cancel |
| T, I, U | Begin transcription, begin insertion, inserted |
| S | Slow processing timer fires |
| V, K, E | Show a live preview, show a correction, clear the preview |
| Z | Fail finalization with no audio or fail transcription with a network error |

[Five Z3 checks](prove.py) use the reachable states and projected edges.
In each processing layout a slow callback is enabled exactly until
the message appears. Starting at rest with zero callbacks, count one
for each S and reset at exit. The inductive step establishes that the
count equals one when the slow message is visible and zero otherwise.
Changing a preview preserves the status, advancing stages keeps a slow
message visible, and leaving processing clears it. Seeing the message
during a long wait requires the scheduler to deliver the callback.
There is no bound on scheduler latency.

The graph merges initial rest and dismissed terminal results. It
represents successful insertion, cancellation, two failures and one
visible coaching notice. It permits arbitrary preview changes during
processing, including edits that may never occur in a real session.
The replay supplies those view inputs directly. It does not check the
order of publisher delivery, the correction animation or text clipping.

The waveform check samples the center bar at 17 phases spanning a full
cycle. It checks for intermediate colors and a matching start and end.
With Reduce Motion simulated, all samples must be the same. The probe
substitutes the clock and motion preference in a temporary copy. It
doesn’t measure frame pacing on a display.

## Mac Undo labels

The original accessibility label promised removal of the first word.
[EditLearningCoordinator.undo](../../macos/JotCore/Sources/Learning/EditLearningCoordinator.swift)
also handles existing entries and merged notices. For example, learning
the casing of an existing word and then selecting Undo turns that casing
rule off. The word stays in the Dictionary.

The new label names the term for a single entry and counts distinct
entries for a batch. Two symbolic checks use the sizes and overlap of two
nonempty batches with unique IDs. Only two identical singleton ID sets
can merge to one entry. A larger batch counts the union, even if Undo
touches two fields of one entry.

The replay queues edits during recording and cancels to show the merged
toast. Each edit creates an entry, learns casing, learns spelling or
changes both fields. The probe reads the toast and button labels, invokes
Undo and compares the affected IDs and fields with the expected changes.
The original label was wrong for 83 of 84 batches of one to three distinct
entries. All 84 now pass, as do the 16 ordered pairs of edits to one ID.
This checks requests to a Dictionary stand-in. The [stale Undo problem](../README.md#dictionary-edits-and-undo)
after a manual edit remains open.

## Processing after three seconds

The [reliability guide](../../docs/design/product-reliability.md) and
the [Swift](../../macos/JotCore/Sources/TranscriptionClient/TimeoutPolicy.swift)
and [Windows](../../windows/src/WhisperJot.Core/Transcription/TimeoutPolicy.cs)
policies specify extra feedback after three seconds. The
[experience guide](../../docs/design/experience.md) describes four seconds.
The checks follow the reliability guide and the existing timeout constant.

- **Mac.** The original layout hid “Still working…” with a partial
  transcript in finalization, transcription and insertion. All six
  probes with and without a preview now display it when the scripted
  three-second timer fires. The graph also covers corrections and
  late changes to the preview after the status appears.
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

### Mac recording clock

The original wall-clock timer changed after all six simulated clock
adjustments at 30 seconds. The recording timer and cancel cue now use
[ContinuousClock](https://developer.apple.com/documentation/swift/continuousclock).
The probe advances that clock separately from the wall clock. All 1,201
half-second samples through ten minutes format correctly. A wall change
of 0, ±1, ±60 or ±120 seconds leaves the displayed 0:30 intact. In nine
cases at 499, 500 and 501 ms with wall shifts of 0 or ±120 seconds, the
cancel cue plays only at 501 ms. The host clock is untouched.

Two symbolic checks cover the whole-second display at any fixed clock
epoch and the strict half-second comparison using the fractional part.
They assume monotonic readings in integer microseconds. The probe uses
Swift durations.

### Correction deadline and missing words

Only a successful insertion waits for the correction. The sweep lasts
550 ms and the marked edit holds the display for 850 ms. Reduce Motion
skips both delays. The Swift replay checks clipboard fallback, interrupted
delivery and secure input under both holds. Each must show its instructions
immediately, clear the preview and leave no delayed result. Starting another
recording and firing the previous dismissal must leave the new pill intact.

A clock rollback
during that hold could leave the warning queue blocked when the result
dismissed. In the previous implementation, a one-second wait could
become 121 seconds if the wall clock moved back two minutes. If it moved
back after the delay was computed, the result could disappear without
showing the queued missing-words warning.

The controller now reads the same continuous clock when setting the
deadline, deciding whether to clear a preview, deferring the result and
checking the queue. Three Z3 obligations cover any nonnegative hold and
completion at or after its start. The requested delay stays between
zero and the original hold. An empty preview waits exactly while the
result would wait. At or after the scheduled result, that deadline no
longer blocks a warning. This assumes no superseding correction, an
eligible idle pill at dismissal and callbacks that do not fire early.
Two controls permit a wall-clock rollback before or after completion.

The offscreen replay uses the extracted deadline assignment and preview
clear guard with a synthetic 1.5-second hold for successful insertion. It combines two warning reasons, four
completion times (0, 500, 1,500 and 2,000 ms) and independent wall-clock
changes of 0 or ±120 seconds before and after completion. Restoring the
wall-clock decisions in a disposable probe gave 24 wrong preview clears,
36 wrong delays and 24 warnings still queued at the scripted dismissal.
These counts can overlap.
All 72 now pass the preview, delay and warning checks. The experiment
compares requested intervals and manually fires timers at the expected
times. It does not measure real animation or task timing.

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

[Z3](prove.py) checks 35 properties with 14 negative controls across
warning order, processing, duration formatting, refresh bounds, placement,
rounding, smoothing and Undo. The arithmetic
uses exact integers and reals, positive sizes, a work area large enough
for the overlay and finite meter gains in the unit interval. It does
not verify floating-point library implementations, physical screens,
actual window focus, accessibility services, WinUI rendering or event
delivery latency.

In disposable copies, restricting the status to empty previews broke
44 of 145 edges. Removing the slow timer's cancellation guard broke
36 edges and changed 12 of 48 subsequent sessions. Counting only the
additional entries broke 80 Undo labels. Making the half-second cancel
threshold inclusive broke three cue checks. The Windows tests detected
a timer reset at lock, a Stop handler that no longer finalized and a
bottom margin with the wrong sign.

## Reproduction

Run `./scripts/verify.sh`, or use the following commands at the root on
a Mac with the project toolchains. The Mac HUD checks and symbolic
checks pass. The Windows probe still reports the two display failures.

```bash
python3 -m verification.hud.notices
python3 -m verification.hud.mac --notices
python3 verification/hud/controls.py
python3 -m verification.hud.check_lean
python3 -m verification.hud.mac
python3 -m verification.hud.windows
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.hud.prove
```
