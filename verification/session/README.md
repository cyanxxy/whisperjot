# Dictation session proofs

[Session.lean](Session.lean) models the pure transition function shared by
[Swift](../../macos/JotCore/Sources/SessionCoordinator/DictationStateMachine.swift)
and [C#](../../windows/src/WhisperJot.Core/Session/DictationStateMachine.cs).
It distinguishes an ignored event from an accepted transition. The
session may process any finite sequence of inputs, including repeated
or out-of-order callbacks.

## What Lean proves

| Theorems | Guarantee |
| --- | --- |
| `terminalStep`, `terminalStable` | Done, failed and cancelled retain their exact outcome or reason through any sequence without a new start. Only a new start can leave those states. |
| `cancelBoundary`, `cancelStaysCancelled` | Cancel works during warmup, held or locked recording, finalization and transcription. Once accepted, no late input can revive the session before a new start. Insertion ignores Cancel. |
| `recordingFailure` | A recording engine failure, including while locked, routes to finalization so captured audio can be handled. |
| `transcriptionGate`, `insertionGate` | Only audio finalization from the finalizing state can enter transcription. Only a ready transcript from the transcribing state can enter insertion. |
| `advances`, `sessionBound` | Rank strictly increases on accepted transitions other than a new start. From warming, at most six more transitions can be accepted without another begin. Ignored events can continue forever. |
| `insertionStep`, `insertionBound`, `oneInsertionPerStart` | An in-progress recording can enter insertion at most once before it needs a new start. Across any finite sequence from idle, insertion entries cannot outnumber accepted starts. Repeated begin events that the reducer ignores do not count. |

The insertion proof counts transitions into warming and inserting.
Its induction allows the sequence to start partway through a session.
Such a session can contribute one extra insertion only while it is still
warming, recording, finalizing or transcribing. Once insertion begins,
that allowance drops to zero. This argument includes cancellation and
failure paths that produce no insertion.

## Connecting the recording pill

[PillSession.lean](PillSession.lean) connects the [pill model](../hud/lean/Pill.lean)
to the session reducer. `matchingStep` checks each legal pill transition.
A preview, timer or other display-only update leaves the session alone.
For a session command the reducer must accept the corresponding event.
Dismissing a result returns the pill to rest while the session retains
its terminal state.

`matchingHistory` lifts this agreement by induction to every accepted
pill history starting at rest. `stopFinalizesRecording` combines it with
the pill's hands-free theorem. After locking and before release, Stop or
cancellation, Stop is visible, the session is recording hands-free and a
Stop click enters finalization. This includes headset startup and coaching
notices that previously hid the button.

The proof runs from pill histories to session histories. The pill model
covers a subset of session paths, including successful insertion and two
representative failures. It does not claim that every possible failure
has a verified presentation.

The [Mac dictation proofs](../dictation/README.md) also start from the
session reducer. They cover tagged replies across restarts, all insertion
outcomes and the menu diagnosis between sessions. A separate offscreen
replay checks all 28 projected states, including all 14 failure reasons.

## Checking the implementations

Run from the repository root with Python 3.9+ and either
[Elan](https://lean-lang.org/install/) or the [pinned Lean version](../lean-toolchain).
The last command also requires the macOS SwiftUI toolchain.

```sh
python3 -m verification.session.check_lean
python3 -m verification.hud.check_lean
python3 -m verification.hud.mac
```

[The session checker](check_lean.py) builds fresh Lean modules in a
temporary directory. The [shared runner](../lean_check.py) treats warnings
as errors and checks each named theorem for unexpected axioms. Only
`propext`, `Classical.choice` and `Quot.sound` are permitted.

The checker generates exhaustive pattern matches for all 28 states and
43 events in the [shared vector](../../shared/vectors/state-machine.json).
Lean checks 1,204 closed equalities by reduction, including all 115
accepted transitions and 1,089 ignored pairs. In the native suites,
[Swift](../../macos/JotCore/Tests/JotCoreTests/SharedVectorSessionTests.swift)
recomputes the table and [Windows Core](../../windows/tests/WhisperJot.Core.Tests/Session/DictationStateMachineTests.cs)
replays every pair. The [offscreen SwiftUI replay](../hud/README.md#connection-to-swiftui)
checks the displayed controls and session stages for the 145 pill edges.
Run `./scripts/verify.sh` for all of these checks.

Disposable copies failed after allowing a late transcript to restart a
cancelled session, accepting a second insertion, skipping finalization
on recording failure, or routing Stop to Cancel. Two altered vectors also
failed, one reporting a secure-field block as an insertion and one
accepting Cancel from idle.

## Limits

The proof accepts arbitrary input order. It assumes the coordinator
serializes the inputs and routes each one to the right session. The native
enumerators, vector translation, compilers and event wiring remain trusted.
No result here proves callback delivery, microphone shutdown, durable
cancellation, recovery, clipboard ownership or how many physical key
events reach an app. In particular, the [refused cancellation write](../README.md#cancellation-followed-by-recovery)
can still allow a new process to recover a recording after the user
cancelled it. Terminal state in memory cannot establish what survived
on disk.
