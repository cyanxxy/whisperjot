# Microphone startup and restart limits

## First-buffer ownership

[AudioCaptureEngine](../../macos/JotCore/Sources/AudioEngine/AudioCaptureEngine.swift)
uses the same `startGraph` for warm starts, cold starts and rebuilds.
It advances the generation under the state lock, releases the lock,
then calls `engine.start()`. A tap callback during that call credits the
new generation. Only a successful return schedules the timer for that
generation. A failed attempt leaves older timers superseded.

Previously the generation advanced after start returned. A callback
during a restart could clear the previous generation's retry count
while leaving the new graph uncredited. The negative control replays
this cycle. Apple's [start reference](https://developer.apple.com/documentation/avfaudio/avaudioengine/start%28%29)
and [tap documentation](https://developer.apple.com/documentation/avfaudio/avaudionode/installaudiotap%28onbus%3Abuffersize%3Aformat%3Atapprovider%3A%29)
do not specify that ordering. The scripted probe exercises the schedule
without establishing whether it occurs on physical hardware.

The [Swift probe](../../macos/JotCore/Tests/JotCoreTests/WatchdogVerificationTests.swift)
uses the production engine, timers, write queue, sink and CAF writer
with a scripted [CaptureGraph](../../macos/JotCore/Sources/AudioEngine/CaptureGraph.swift).
Each supplied buffer has 1,600 Float32 samples at 16 kHz. A different
amplitude on each start avoids the repeated-input detector. A 60-second
stall interval isolates first-buffer checks. The production interval
for detecting a later stall is two seconds.

| Expected script outcome | Starts | Saved and forwarded frames | Gap positions in seconds | Engine death callbacks |
| --- | ---: | ---: | --- | ---: |
| No audio | 3 | 0 | None | 1 |
| A buffer just after start returns | 1 | 1,600 | None | 0 |
| A buffer during start | 1 | 1,600 | None | 0 |
| Silent first start, buffer during restart | 2 | 1,600 | None | 0 |

The signal probes allow three seconds for one start or five seconds
when the first graph is silent. The no-signal control allows ten seconds
for the failure callback. All probes stop early at five starts or failure.

## Bounds on restarts

[check.py](check.py) explores successful graph starts. Each graph gets
zero or one fresh buffer, then no further delivery before a timeout or
configuration change. Old timers are ignored. A state records whether
the current generation has received a buffer and the three restart
counters. Absolute generations, elapsed time, sample values, gap history
and byte counts cannot affect those decisions under these assumptions.

| Arrivals and restart causes | States | Transitions | Maximum starts |
| --- | ---: | ---: | ---: |
| No callbacks, first-buffer timer | 3 | 2 | 3 |
| One credited callback on every graph, stall timer | 3 | 2 | 3 |
| Either of those arrivals, both timers | 12 | 16 | 9 |
| Same arrivals, plus configuration changes | 72 | 216 | 24 |
| Also allow callbacks during startup | 72 | 324 | 24 |

The search checks for a path back to each reachable
state, then computes the longest path when no cycle exists. A control
clears the stall counter on every restart and must produce a cycle. A second control advances the generation after
start returns and must cycle with only during-start arrivals.

[prove.py](prove.py) checks ten Z3 obligations and two negative controls.
Six checks concern startup credit, stop, superseded timers, current input, stall samples
and obsolete configuration notices. Four check a decreasing integer
when callbacks are credited to the correct start. Give each remaining
stall and configuration restart three units. Add the remaining
first-buffer retries if the graph has received no input. This gives
at most 23 units at the first start, including two first-buffer retries.
A configuration change or stall consumes three units and can restore
at most two. A first-buffer restart consumes at least one. With at most
five configuration changes and two stalls, that permits 23 restarts
plus the initial start. The proof generalizes the unit cost to the
first-buffer limit plus one. The controls demonstrate a miscredited
callback and an unchanged rank.

This bound covers those three causes only. It assumes separate checks
of the stop flag, monotonically increasing counters without overflow,
no new callback after the sampled prefix on each graph and one active
capture session. It does not bound the duration of a working graph or
include [stuck-input restarts](../mixing/README.md#channels-and-repeated-silence),
failed device calls, process suspension, delayed teardown or races between
two sessions.

## Speech lost before the first saved frame

The engine reports that the first-buffer watchdog restarted the microphone
with nothing saved. The coordinator treats that as a lost opening only when
the user was told to speak at key-down. The decision about the cue is taken
once, before `.warming` is published, and the app plays the cue from it.

[opening.py](opening.py) explores one recording from key-down to its result,
with up to five route changes, two first-buffer restarts, the first sound,
key-up and a transport that can change at any point. In all 540 finished
recordings among 1,104 states, a warning appears exactly when a watchdog
restart happened with no saved frame after an immediate cue. Three controls
must fail: relying on a positive gap, treating every marker at zero as loss,
and asking for the transport at the restart.

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/OpeningAudioTests.swift)
replay all 83 orders of at most five route changes and two silent starts on
the production engine, each ending in sound. They then drive whole
dictations and check the notice, Return and the saved samples. Each scripted
graph answers inside `start()`, so machine load cannot change an outcome.
They do not show how often a real microphone starts silent, or whether
anybody spoke during the lost interval. The flag is not saved, so a
recording recovered after a crash does not carry the warning. It is never
followed by Return.

## Text from overlapping decoder windows

[decoding.py](decoding.py) checks 2,712 histories over one to four
recorded units, three chunk widths, short feeds, conversion failures,
independently failed windows and cancellation. The observer computes the
set of recorded samples actually covered by successful centers. Five
controls illustrate why byte count or window count alone is insufficient.
The [symbolic check](prove.py) proves the ceiling relation for arbitrary
positive frame and chunk counts. It assumes one update per successful
window and none for a skipped one.

Both verification commands run `python3 verification/watchdog/decoding.py --source`
after SwiftPM has resolved dependencies. The check compares the exact
FluidAudio 0.18.5 converter and window manager with the reviewed source
and checks the Float32 fast path in the Swift adapter. Recheck those
sources and run the [seam probe](../../macos/JotCore/Tests/JotCoreTests/ParakeetSeamProbeTests.swift)
before moving the dependency pin.

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/ParakeetCoverageTests.swift)
exercise 452 feed and window combinations plus late cancellation, duplicate
updates, stalled work, long recordings, and single fallback through the
coordinator. With v3 installed, run the speech comparison separately.

```bash
JOT_E2E=1 ./macos/scripts/test.sh --filter ParakeetSeamProbeTests
```

On 2026-12-31 a token-update subscriber changed one of 66 generated clips.
The new single-consumer transcription stream matched the original
unsupervised decoder on all 66. Real v3 also accepted 20 lengths from one
sample through 352,001 frames, with speech and with silence. Live used six
clips crossing one and two window boundaries. The boundary cases used
test doubles for boosting. A [separate probe](../runtime/README.md#checking-prepared-models)
ran a short sentence on both ASR variants with the real CTC model.
These checks cover decoder
completeness. They cannot establish recognition accuracy.

## Binding the decisions to Swift

The Swift suite calls the production [lifecycle rules](../../macos/JotCore/Sources/AudioEngine/CaptureLifecycle.swift).
It checks 1,920 timer decisions for generations one through eight with
all earlier armed and delivered generations, zero through three restarts
and both stop flags. Another 225 reuse checks combine two device IDs or
unknown with four rates or unknown on both sides. The 504 configuration
checks cover all stop, current-engine and running flags, both device
selections and counts zero through six. Unknown sample rates defer to
the watchdog when device IDs agree.

[pool.py](pool.py) compiles [WarmEnginePool](../../macos/JotCore/Sources/AudioEngine/WarmEnginePool.swift)
with a deterministic [Swift scheduler](Pool.swift). It keeps the actual
generation, cached engine, build flag, invalidation and take logic.
The probe substitutes engine identity, permission status, the detached
build, main-actor publication and logging. Every seven-step word over
these seven events runs from an empty authorized pool.

| Code | Event |
| ---: | --- |
| 0 | Request a spare |
| 1 | Invalidate the current route and request a replacement |
| 2 | Take an engine |
| 3 | Toggle the authorization answer |
| 4 | Finish a scheduled build successfully |
| 5 | Fail a scheduled build |
| 6 | Deliver a queued result |

A completion without work is a no-op. An independent observer tracks
whether a build is pending, whether a refresh has invalidated it and
which engine, if any, can be handed out. Two final takes check the
cached identity and single consumption. All 823,543 words passed.
The permission check is observed at scheduling time. Worker execution
is atomic in this probe. It does not establish hardware behavior,
permission changes during work, actor deallocation or OS task timing.

Scratch versions that admitted stale results, scheduled overlapping
builds, ignored authorization at scheduling or reused an engine all
failed the probe. In a separate disposable build, accepting changed
sample rates broke 36 reuse cases. Ignoring stop broke 63 configuration
cases. Allowing an extra first-buffer restart broke 36 timer decisions
and caused the silent microphone to start four times instead of three.

## Reproduction

Run `./scripts/verify.sh`, or run the commands below from the root. The first
one also runs `opening.py` and `decoding.py`.
The timing tests require `JOT_VERIFY=1`.

```bash
python3 verification/watchdog/check.py
python3 verification/watchdog/pool.py
./macos/scripts/test.sh --filter 'OpeningAudioTests|ParakeetCoverageTests'
JOT_E2E=1 ./macos/scripts/test.sh --filter ParakeetSeamProbeTests
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.watchdog.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter WatchdogVerificationTests
```


## Onboarding microphone checks

The [mic check](../../macos/JotCore/Sources/AudioEngine/MicrophoneCheck.swift)
meters the same capture graph as dictation. It keeps only levels in memory.
The [scripted tests](../../macos/JotCore/Tests/JotCoreTests/MicrophoneCheckTests.swift)
replay a Bluetooth to built-in switch with a zero-channel format, a delayed
default change, a rejected selection, a persistent failure followed by
Retry, rapid reselection, repeated samples, loss before the first buffer
and closing setup during a wait. The pool replay also retires a warm-up
that completes after setup takes the microphone.

The [device tests](../../macos/JotCore/Tests/JotCoreTests/AudioInputDevicesTests.swift)
cover input eligibility flags and temporary aggregate names. The
`CADefaultDeviceAggregate-` prefix was observed locally and is undocumented.
These tests use simulated devices. Actual driver timing and permission
prompts require a physical Mac.
