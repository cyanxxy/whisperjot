# Mac 0.4 · Opening words lost while the microphone restarts

## C1 · A silent first start can lose words and still press Return · High

In 0.3.5 (`be40869`), dictate on a microphone that is not Bluetooth, with
automatic Return on.

1. At key-down the [controller](../../../macos/App/Sources/DictationController.swift)
   plays the start cue and shows the listening pill at once. Only Bluetooth
   waits for the first sound (`cueWaitsForAudio`).
2. The engine starts but delivers no buffer. After 0.6 s for built-in, USB,
   Thunderbolt and display microphones, or 1 s for an unknown transport,
   `checkFirstBuffer` in the [capture engine](../../../macos/JotCore/Sources/AudioEngine/AudioCaptureEngine.swift)
   rebuilds the graph. A second silent start repeats this.
3. No frames were written, so the restart adds no gap marker. It does not set
   `lostOpeningAudio` either. Only a refused buffer sets that flag.
4. The rebuilt microphone works. The service returns a complete transcript of
   what remains. The [coordinator](../../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
   sees no missing words, shows no warning and lets insertion press Return.

The user was told to speak for at least 0.6 s that nobody recorded. Whether
they did speak then is unknown, as it is for any later gap. How often a real
microphone starts silent has not been measured.

### Required behavior

- Treat a first-buffer watchdog restart as lost opening audio when nothing has
  been saved yet and the user was already told to speak. Deliver the words with
  the existing dropped-microphone notice and no automatic Return. This applies
  to live and batch results.
- Decide once at key-down whether the cue waits for sound, before `.warming`
  is published. The coordinator keeps that decision, and the controller reads
  it instead of asking for the transport again. The default input can change
  between the cue and the restart, so the transport at restart time is not
  evidence of what the user was told.
- The engine reports only the fact that it restarted before the first saved
  frame. The coordinator combines it with the cue decision into the existing
  `lostOpeningAudio`. Do not add a gap marker at zero. That value already
  means a harmless route change, and saved metadata would become ambiguous.
- Do not warn when the cue was still waiting for sound, as on Bluetooth. Do not
  warn for a configuration change before the first buffer when the rebuilt
  microphone then delivers in time. If that rebuilt graph is itself silent and
  the watchdog restarts it, the rule above applies.
- When the opening was lost and the rest is discarded locally as too short,
  too quiet or flat, report the microphone failure, not “no speech”. Today
  only the too-short case does this, and only when a gap marker exists. This
  does not depend on how long the key was held. The 0.8 s limit for an
  accidental press is longer than the 0.6 s watchdog, so it would hide a real
  loss. That limit still applies to a clip with no frames at all, and to a
  short clip whose only evidence is a gap marker.
- A clip the speech detector rejects keeps its present result, “no speech”,
  even after a lost opening. That decision belongs to the speech policy and
  does not change here. Nothing is inserted, so no Return can follow.
- When the result is also partial, report `.modelStoppedEarly`, as for every
  other gap. Both notices prevent Return, and only this one suggests a Retry
  that can recover words. A Retry cannot recover an opening nobody recorded.
- Keep the deadlines, the two-restart limit, the zero-frame failure and the
  existing handling of refused buffers, later gaps and partial results.

The flag lives in memory, like the current one. A recording recovered after a
crash goes to History only and never presses Return. The Windows coordinator
has a [separate known gap](../../../verification/capture/README.md) and is not
part of this change.

### Checks

1. **Engine.** Add a first-buffer deadline parameter beside `stallAfter`, and
   pass the cue decision to the coordinator as a closure. The results then do
   not depend on the test machine's microphone or on `JOT_VERIFY`. The
   [opening tests](../../../macos/JotCore/Tests/JotCoreTests/OpeningAudioTests.swift)
   script each graph to answer inside `start()`, before its deadline is armed,
   so a slow machine cannot turn sound into silence. They check the new fact with zero, one and two silent starts, a buffer during
   start, a buffer just before the deadline, stop before the deadline and a
   restart after audio was saved. Gap markers stay empty for an opening restart.
2. **Whole dictation.** Drive the real engine, coordinator and insertion with
   scripted microphones and a Return spy. The saved audio must equal the samples delivered after
   the restart.

   | Cue at key-down | Before the first buffer | Notice | Return |
   | --- | --- | --- | --- |
   | Immediate | One or two silent starts | Yes | No |
   | Immediate | None | No | Yes |
   | Immediate | Route change, then sound | No | Yes |
   | Immediate | Route change, then a silent start | Yes | No |
   | Waits for sound | One silent start | No | Yes |

   Repeat the first row with a live result and a partial result. The partial
   one expects `.modelStoppedEarly`, the others `.microphoneDroppedOut`. Change the
   reported transport after key-down in both directions and expect no change.
   Follow a lost opening with audio that is too short, too quiet or flat,
   on a hold under 0.8 s, and expect the microphone failure. Without the lost
   opening, the same audio stays “no speech”.
3. **Model.** Extend the [restart model](../../../verification/watchdog/check.py)
   with the cue decision, saved frames and the final verdict. Explore every
   order of up to five configuration changes, two first-buffer restarts, sound,
   key-up and the result. A warning for this cause appears exactly when a
   watchdog restart happened with no saved frames after an immediate cue. Bind
   the verdict to the same cases in Swift.
4. **Negative controls.** Each must fail: the current positive-gap rule,
   treating every zero marker as loss, and reading the transport at restart
   time instead of the key-down decision.

These checks script the microphone. They do not show how often a device starts
silent, how long a real route change takes or whether the lost interval held
speech.
