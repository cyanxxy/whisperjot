# Mac 0.4 · Shortcut startup, restart and setup feedback

## K1 · A late shortcut can start recording without the pill · High

In 0.3.5, delay [tap creation](../../../macos/JotCore/Sources/HotkeyEngine/EventTapEngine.swift)
past the two-second wait. The worker can report running after the owner
returned failure. Neither the health timer nor the pill starts.

**Acceptance.** Readiness, timeout, failure and Stop decide a start
once. A timeout retires the worker and frees the slot for retry. Stop
releases a waiting owner immediately. Only the winning generation can
attach a source, enable the tap, classify an event, resync the keyboard,
schedule timers or deliver input. A healthy repeat start leaves the
single monitor and any unresolved service diagnosis alone.

A persistently slow tap must not block every permission poll. After a
timeout, wait at least 5 seconds, then 15, then 60 between automatic
attempts. This gives a transient failure two early retries and caps the
long-term rate at one per minute. A grant change, explicit retry, or
reactivating the app permits a fresh attempt. Successful startup clears
the delay. Check both sides of each deadline with a controlled clock.
A poll two seconds after a timeout must not launch another worker.

## K2 · Stopping at rest can lose the next press · High

Hold a key, have the begin refused or the session end externally, then
revoke access. Release while the tap is off. After reactivation the
[router](../../../macos/JotCore/Sources/HotkeyEngine/HotkeyRouter.swift)
still sees a held key. A begin queued before Stop can also run afterward.

**Acceptance.** Retire held edges, swallowed keys, external ownership,
gesture phase, residual releases, deadlines and pending effects. Preserve
the binding, Space delay, double-tap setting and increasing press and
timer IDs. Never invent a down. Reject obsolete generation tags in Core
when the controller consumes queued intents, before side effects. Keep
the stop path while a session is live. Recheck access as it returns to
rest and retire a revoked tap without waiting for another poll.

## K3 · Feedback disappears before the shortcut starts · High

With permissions off, retry offline or try to save a correction to a
read-only recording. The [controller](../../../macos/App/Sources/DictationController.swift)
changes the pill's text but never shows [its panel](../../../macos/App/Sources/HUD/PillHUDController.swift).
Conversely, an earlier active tap can leave a clickable dot after Stop.

**Acceptance.** Start hidden. Apply the panel rule to every state,
including errors, History and recovery notices, Paste Last, learned-word
Undo and dismissal. Resting shows a dot only with an active tap and the
preference on. Activation, revocation and preference changes preserve
an outstanding notice until dismissal. Order out a hidden inactive panel.
Showing feedback never requests access or starts the tap. A locked
recording retains Stop.

## K4 · Limited typing access masks service failures · Medium

With a scoped grant and a saved key, return an auth or model-access
failure. After the toast [the menu](../../../macos/JotCore/Sources/SessionCoordinator/MenuBarStatus.swift)
shows only the scope message and an idle icon.

**Acceptance.** At rest, real setup blockers come first, then an
unresolved service error, then the scope message. Keep the chosen-apps
action in all scoped cases. Listening and processing still take priority.
Starting the shortcut cannot clear a service error. R3 covers matching
provider notifications and successful retry callbacks.

The service that answered owns its diagnosis even if another service
is selected when the reply arrives. Apply that result synchronously
before delayed HUD delivery. A late successful retry cannot clear a
different service's error. See [R3](selection.md) for stale targets and
the provider-switch replays.

## Deterministic evidence

- **K1–K2.** Interleave worker success or failure, owner timeout or
  acknowledgment, Stop and one restart for two generations. Include one
  queued begin, late timer and late completion. Assert single ownership
  and retirement. Admitting late success or old input must produce a
  counterexample. In Core inject worker readiness and wait outcomes,
  without installing a system tap. For all four modifiers with double-tap
  on and off, miss a release during Stop, then check hold, Space lock,
  Esc and normal typing. Through the coordinator, scripted microphone,
  gated recognizer, temporary History and delivery spy, require zero
  recordings for a revoked queued press and one recording, transcript
  and delivery for the first new hold.
- **K3.** Test the resting rule in Core and extend the offscreen HUD
  replay with a panel spy. Check a failed History action, errors, Undo,
  dismissal, revocation, preference changes and a later hands-free stop.
- **K4.** Update Menu.lean, its generated examples, PresentationVerificationTests
  and the HUD receipts together. Prove the scoped action survives and
  check all modeled states with every setup gap and prior diagnosis.

The checks simulate scheduling and grants. Physical tap installation,
revocation in System Settings and VoiceOver still need a signed Mac smoke
test. Do not change host permissions or use live credentials in these checks.
