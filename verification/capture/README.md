# Capture gaps and automatic submission

The Mac capture engine now distinguishes a refused opening packet from a
device change at zero. The original implementations treated both as startup. Two
different failures can produce that same timestamp. The tests below use
temporary recordings, synthetic input and scripted recognition. No audio
is sent to an external service and no real key is pressed.

## Lost opening audio

1. Deliver ten or more nonempty microphone buffers. Fail conversion on
   the Mac or fail the first file write on Windows, then resume normally.
2. The capture engine records a gap at the number of frames already
   written, which is zero. The first buffer never reaches transcription.
3. Return a complete transcript of the remaining audio. Originally, both coordinators
   insert the result and omit the missing-words warning. On Mac, with
   automatic submission enabled and focus unchanged, the insertion path
   also requests Return.

The [Mac audio engine](../../macos/JotCore/Sources/AudioEngine/AudioCaptureEngine.swift)
meters the buffer before conversion. Its first level can trigger
`onFirstAudio` even if conversion of that buffer fails. The
[Mac coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
also checks the separate opening-loss flag alongside positive offsets and terminal errors.
That decision supplies `allowSubmit` to the
[insertion coordinator](../../macos/JotCore/Sources/InsertionEngine/InsertionCoordinator.swift).
The [Windows coordinator](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs)
still checks offsets and terminal errors alone. The Windows check ends at insertion and the
warning event. It makes no claim about Return on Windows.

The [Swift test](../../macos/JotCore/Tests/JotCoreTests/CaptureVerificationTests.swift)
checks all 16 conversion outcomes for the first four 100 ms buffers,
followed by one uninterrupted second. Each runs with a complete and a
partial model result. It checks the surviving samples in the actual CAF
at the transcription boundary, saved gaps, insertion, warning and Return
callback. Before the fix, four of the 32 cases lost the first one to four buffers, had no
later gap, and requested Return without warning. Positive gap markers
prevented Return, as did a partial model result. The first-audio callback
is observed separately. Its exact position depends on scheduling. The Mac regression checks all 32 outcomes with the opening-loss flag.

The [Windows test](CaptureProbe.cs) exercises no refused writes, one or
two leading refusals, and one or two refusals after a successful write,
each with a complete or partial result. Only the two leading refusal cases
with complete results missed the warning. A normal microphone startup
without lost input should remain distinguishable from either failure.

## Windows restart while the writer is behind

The [capture thread](../../windows/src/WhisperJot.Platform.Windows/WasapiCapture.cs)
records a restart at `CapturedSeconds`, derived from the writer's current
duration. The writer may still have pre-restart packets in its channel.
For example, queue 300 ms of sound, reopen the device before any write,
then capture another 700 ms. The writer saves all ten packets in order.
The marker belongs between the third and fourth packets but lands at zero.
The recording can have a real interruption even though no queued bytes
were lost.

The test covers a successful reopen before packet 1 through 10, with
every possible count of preceding packets already written. For each of
55 schedules it checks the actual PCM file, stored marker and warning
event. It runs the marker and warning assertions separately.

| Writer state at restart | Schedules | Marker too early | Missing final warning |
| --- | ---: | ---: | ---: |
| Caught up, including genuine startup | 10 | 0 | 0 |
| Part of the preceding audio saved | 36 | 36 | 0 |
| All preceding audio still queued | 9 | 9 | 9 |

The device-change hint during capture and the missing-words warning
after insertion are distinct. These tests check the latter. They do
not estimate how frequently the writer falls behind on a real machine.

## What was verified

[check.py](check.py) explores a finite queue of seven ordered packets.
The first six may succeed or fail. The final packet succeeds unless the
Windows writer has already stopped after three consecutive failures.
Receive, write and forward steps interleave with at most one Windows
reopen before a packet. The Mac model represents a refused conversion,
which does not advance the disk failure counter. Identical states share
their future exploration.

| Model | Reachable states | Transitions | Terminal states |
| --- | ---: | ---: | ---: |
| Mac | 685 | 1,044 | 64 |
| Windows | 9,931 | 14,896 | 1,022 |

The sink stays an ordered prefix of the written stream and catches up on
drain. A reported partial result always warns in the model. Six negative
controls across both platforms check that sending a refused packet,
ignoring a partial result or failing to reset the Windows counter is
detected. The command returns failure for the gap counterexamples.

[induction.py](induction.py) uses Z3 to check eleven arithmetic obligations.
For arbitrary positive packet lengths, start with empty outputs and assume
a serial writer consuming a FIFO, atomic appends or total refusals and a
synchronous sink accepting every committed packet. After each callback,
received frames divide into queued, dropped and saved frames. Taking any
two output positions, their original input positions stay strictly ordered.
Each forwarded position has the same source as its counterpart on disk.
Three controls break ordering, write-before-forward and the opening warning. The
timestamp checks use integer frame positions, one restart with no write
loss or one contiguous refusal with no terminal error. The solver checks
the translated rules, not the compiled programs.

[probe.py](probe.py) builds a temporary .NET test project against the
repository's Core using its package pins and test dispatcher. It extracts
the production Windows channel, restart marker, writer loop, metering and
stop code. The probe schedules the device side at a specified sink
callback or before writing begins. It injects an I/O exception immediately
before selected writes, feeds the resulting capture summary into the
coordinator and provides a device-change notification on reopen. A
separate test covers 64 write outcomes over six packets plus ten good
packets, including the three-failure cutoff. At every sink callback the
file contents must exactly equal the forwarded prefix. All 64 passed.

The [Windows device recovery probe](../reopen/README.md) runs the managed
loop, including the first open, reopen attempts, cancellation and stop
deadline. It links terminal notifications to the coordinator and checks
the explicit release sequence with symbolic resources.

The same portable project also exercises the [managed packet pump](../mixing/README.md#windows-packet-flags)
with a simulated device and memory lease. The [Mac conversion probes](../mixing/README.md#duration-at-stop)
check for audio still buffered at stop.

The separate [durability probes](../durability/README.md) check process
termination after a sink call and inject a short file write followed
by an exception.

The probes do not run the Windows COM device pump, native UI, real
Accessibility insertion, partial OS writes, power loss, sink exceptions,
cancellation, or overlapping restarts. A successful file read here
establishes visibility to the process. It cannot establish physical
durability. The Mac test injects conversion failures only.

## Reproduction

Run [the full command](../../scripts/verify.sh) or run each command below
from the repository root. The arithmetic proof should pass. The state
exploration and Windows reproduction still report Windows failures.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.capture.induction
python3 verification/capture/check.py
python3 verification/capture/probe.py
JOT_VERIFY=1 ./macos/scripts/test.sh --filter CaptureVerificationTests
```
