# Microphone startup and restart limits

The Mac can restart a microphone that has already delivered a buffer
if the callback arrives before the first-buffer watchdog is armed.
The internal capture interface permits this schedule. Its occurrence on
a physical device remains unconfirmed.

## Conditional risk from an early callback

[AudioCaptureEngine](../../macos/JotCore/Sources/AudioEngine/AudioCaptureEngine.swift)
installs the tap before calling `engine.start()`. After that call returns,
`armFirstBufferWatchdog` increments `startGeneration`. A buffer arriving
inside this interval enters `ingest` with the previous generation number.
It reaches the recording and live sink, but the next timeout sees no
delivery for the current start.

1. Begin with both generation counters at zero. Deliver one buffer
   before the first start returns. The new timer is armed for generation
   one. The recorded delivery still belongs to zero.
2. With no further input on this graph, the timer requests a rebuild.
   The restart count is now one.
3. During the second start a fresh buffer advances the delivered
   generation to one and clears the restart count. The timer is then
   armed for generation two. Its delivery is again one generation behind.
4. The next timeout can repeat step two. The first-buffer budget alone
   cannot bound this sequence. Key release, cancellation, a later buffer
   or the coordinator's independent ten-minute limit can end it.

The [Swift probe](../../macos/JotCore/Tests/JotCoreTests/WatchdogVerificationTests.swift)
uses the production engine, timers, write queue, sink and CAF writer
with a scripted [CaptureGraph](../../macos/JotCore/Sources/AudioEngine/CaptureGraph.swift).
Each supplied buffer has 1,600 Float32 samples at 16 kHz. A different
amplitude on each start avoids the repeated-input detector. A 60-second
stall interval isolates first-buffer checks. The production interval
for detecting a later stall is two seconds.

| Script | Starts | Saved and forwarded frames | Gap positions in seconds | Engine death callbacks |
| --- | ---: | ---: | --- | ---: |
| No audio | 3 | 0 | None | 1 |
| A buffer just after start returns | 1 | 1,600 | None | 0 |
| A buffer during each start | 5 | 8,000 | 0.1, 0.2, 0.3, 0.4 | 0 |

The two signal probes stop after three seconds or five starts, whichever
comes first. The no-signal control allows ten seconds for the failure
callback. Counts can vary with timer delivery and device transport.
The assertion checks whether a signal prevents a first-buffer restart.
The real tap does not run in this test. Apple's
[start reference](https://developer.apple.com/documentation/avfaudio/avaudioengine/start%28%29)
does not establish the order between a callback and the app updating
its generation counter. A single early buffer followed by a timely
second buffer would give the new generation credit.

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
| Also allow callbacks during startup | 72 | 324 | Repeating state |
| Credit each early callback to the graph that produced it | 72 | 324 | 24 |

The last row is a comparison model. The real callback order corresponds
to the preceding row. The search checks for a path back to each reachable
state, then computes the longest path when no cycle exists. A control
clears the stall counter on every restart and must produce a cycle.

[prove.py](prove.py) checks nine Z3 obligations and two negative controls.
Five checks concern stop, superseded timers, current input, stall samples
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

Run `./scripts/verify.sh`, or run the commands below from the root.
The model and Swift timing test expose the conditional startup risk.
The solver and isolated pool replay pass.

```bash
python3 verification/watchdog/check.py
python3 verification/watchdog/pool.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.watchdog.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter WatchdogVerificationTests
```
