# Mac 0.4 · Recovering from setup checks

## M1 · A successful sound check keeps the shortcut blocked · High

On a configured Mac, run setup, pass the microphone test and leave the
success page open. Switch back to a text editor and hold the shortcut.
[MicrophoneCheck](../../../macos/JotCore/Sources/AudioEngine/MicrophoneCheck.swift)
already closed the meter after hearing seven qualifying buffers, but
only a failure clears `isActive` on return. The
[controller](../../../macos/App/Sources/DictationController.swift)
silently refuses the hold and redirects a hands-free start back to setup.
[WarmEnginePool](../../../macos/JotCore/Sources/AudioEngine/WarmEnginePool.swift)
also stays suspended until the user leaves that page.

**Required behavior.** Release microphone ownership when the current
operation has actually closed its graph, including after success. Keep
the `heard` result and Continue button until navigation or another test.
Never forward level-check audio into a dictation. Replacing a test while
its predecessor drains must keep the block continuous. A stale completion
cannot release its successor's microphone. Stop or close after success
must be idempotent. A route change after success only updates the device
list. Check whether a test can start before claiming an idle microphone,
so a test requested during dictation never interrupts the recording.

**Checks.** With scripted input, gate the graph close after the seventh
qualifying buffer. Observe ownership before and after close and require
one activity start and one end. Confirm that the graph stops before
prewarming resumes. Exhaustively model two generations with success,
failure, Stop, Test Again and a route change on either side of the first
close. Check mutual exclusion and isolation from old completions. Assert
that a live meter always excludes capture and that the last completed
operation releases ownership. A failure-only release must fail that check.
With the success page still open, exercise the next hold and hands-free
start separately through a scripted dictation. Only the new recording's
samples may reach the service. Check the resulting words at the cursor
and in History.

The menu's microphone picker delegates to setup only during an active
check that is still on the microphone page. Once the meter has closed,
the menu changes the system input normally. Test that choice at rest
and during hands-free dictation with the success page still open. It
must not restart the check or replace the successful result. A failed
system switch still reports the existing menu notice. The picker on
the setup page can explicitly request a new check.

## M2 · Late permission grants can strand Try It and Review · High

Defer typing access, reach Try It or Review and grant access externally.
[SetupWatch](../../../macos/App/Sources/Windows/OnboardingPractice.swift)
asks the controller to activate the shortcut only on entry. The normal
permission recheck deliberately skips activation while the wizard is
open. The user can see both grants yet still be sent back to repair the
shortcut. [Typing access](../../../macos/App/Sources/Windows/OnboardingPermissions.swift)
can also miss a delayed event-posting grant if the first poll sees it
before the screen has marked the key as missing.

**Required behavior.** On Try It, Review and the typing repair page,
reconcile the current grants and tap state on entry, app reactivation
and permission changes observed by the existing watch. Reconcile synchronously
against the current screen in the controller. A queued notification
cannot authorize a start. A newly eligible shortcut gets one start
attempt at rest. Measure the settling interval from that attempt,
including on a late grant. A delayed permission to post
events gets one fresh attempt even after tap creation failed. A stable
failure offers explicit repair without repeated start attempts or
permission prompts. A racing start or stale observer from a previous
screen cannot activate the tap on Welcome. Observing a grant never
starts a recording. Revocation at rest disables the key. Permission changes
during recording preserve its stop path and reconcile again at rest.
Use the [shortcut ownership rules](shortcuts.md) for stale starts.

**Checks.** Replay all three typing scopes, microphone denied or granted,
event posting off or on and a stopped, denied or running tap. Cross Try It,
Review and typing repair with Welcome as the negative control. Exercise
both grant orders, posting permission delayed by one observation, repeated
identical observations, back navigation, revocation and one failed start.
Use injected snapshots and a tap spy, with no system permission changes.
Check the controller's actual watch binding as well as the decision in
Core. With one transition from blocked to eligible and an inactive tap,
the model must admit one attempt and no recording. A stale screen or
unchanged failed snapshot admits none. Suppressing the grant transition
must fail the replay. Deliver a late grant on Try It, check that it
captures nothing, then exercise the first scripted dictation end to end.

## Hidden panel check

No separate click-blocking defect was reproduced on macOS 27.3.1.
On 2026-12-31 a temporary nonactivating panel used the production SwiftUI
pill and panel configuration with controlled placement. AppKit's
[mouse-down hit test](https://developer.apple.com/documentation/appkit/nswindow/windownumber(at:belowwindowwithwindownumber:))
returned the hidden panel at zero of 1,536 sampled points across its
600 × 96 point frame. The transparent margin also passed through during
the idle-to-hidden transition. A second panel beneath remained hittable.
No clicks were sent. This checks sampled pixels on one OS build and
does not establish hit behavior on every display or animation frame.
