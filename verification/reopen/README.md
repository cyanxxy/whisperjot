# Windows microphone recovery

A failure can leave WhisperJot showing **Recording** after the microphone
or disk writer has stopped working. The Windows coordinator loses the
failure when it handles that notification before it handles the successful
start. The ordering is reproducible with the managed capture loop and
the real coordinator. Two additional risks depend on delays at the device
boundary.

## Failure before the owner processes startup

[WasapiCapture.CaptureLoop](../../windows/src/WhisperJot.Platform.Windows/WasapiCapture.cs)
signals that the device opened and starts pumping packets. The start
continuation, the device thread and the writer can post to the owner
independently. Resolving the opening task does not guarantee that the
owner has handled the result.

1. Open a device and pause publication of the startup continuation
   before it enters the owner's FIFO. Deliver 8,000 samples.
2. Lose the stream and exhaust the reopen attempts, or fail three writes.
   Deliver the terminal notification to the owner.
3. [DictationCoordinator](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs)
   still owns the correct engine. Both `HandleEngineDeath` and
   `HandleWriteFailure` return because the session is warming.
4. Resume the startup continuation. `StartCaptureIfStillWarmingAsync`
   enters recording. The failed loop has ended or the writer discards
   subsequent packets. No second notification is required of either
   component. Further speech can be lost until a separate stop or the
   ten-minute cap.

The [pill presenter](../../windows/src/WhisperJot.Core/Presentation/PillPresenter.cs)
maps this state to the listening meter for a held or locked recording.
The tests inspect coordinator state. They do not render the WinUI window.

The [connected test](RecoveryTests.cs) pauses the opening continuation
at the existing test dispatcher's publication boundary. It never moves
an already queued callback. One control enqueues the continuation before
the fault. The second order publishes it after the owner has handled the
fault. The probe checks the state after four seconds on the owner clock
and cancels any remaining recording for cleanup.

| Fault after a successful open | Startup delivered first | Fault delivered first |
| --- | --- | --- |
| Two-second stall with failed recovery | Finalized | Still recording |
| Device invalidated, resources invalidated or service stopped, each with failed recovery | All three finalized | All three still recording |
| An unrelated capture error | Finalized | Still recording |
| Three successive disk write refusals | Finalized | Still recording |

All six controls inserted the stub result and recorded the corresponding
error. A separate coordinator test crosses both notification types with
locked and held recording, zero or one second of audio and both event
orders. All eight early notices were lost. All eight controls stopped
exactly once and called transcription only when audio was available.
The [capture interface](../../windows/src/WhisperJot.Core/Audio/IAudioCapture.cs)
specifies that these events occur at most once and must end recording.

## Conditional risks at the stop deadline

**Late start after Esc.** Begin a session and defer running the capture
worker. Cancel while the coordinator is warming. The stop deadline
expires after three seconds. The writer closes, the folder disappears
and the owner finishes teardown. Running the worker now still calls
the simulated device open and reads a packet before closing. The channel
is closed and nothing is transcribed. This also happens after cancelling
the start wait directly or allowing its five-second timeout to expire
and then waiting three seconds for stop. The test models a delayed
worker, without opening a physical microphone. It establishes a call
after cancellation, not how long a hardware device could stay active.

**Tail missing without a warning.** Save 8,000 frames. The endpoint
announces a final 1,600-frame packet. Hold its data while the user stops.
When the stop deadline expires first, the writer channel closes before
the packet can be offered. The file and sink agree, so comparing only
those two copies misses the loss. The probe passes the actual summary
and file to a coordinator with a scripted recognizer.

| Delay before the final packet returns | File and sink frames | Result |
| --- | ---: | --- |
| 0, 100, 1,999, 2,000 or 2,999 ms | 9,600 | All samples present |
| 3,000 ms with timeout processed first, or 3,500 ms | 8,000 | Text inserted without a missing-words warning |

The deadline intentionally bounds the wait for a hung device. The
problem is the missing indication that the recording may be incomplete.
The marker from a later device error cannot update the already returned
summary. Neither delay experiment estimates how often a Windows device
or scheduler produces these conditions.

## Recovery and lifetime checks

[probe.py](probe.py) compiles the managed Windows code against the
repository's Core and pinned test packages in a temporary project. It
keeps the production retry loop, event handlers, writer, stop wait and
summary. A [scripted endpoint](Endpoint.cs) supplies waits, packets and
distinct symbolic values for native error names. The open timeout uses a
separate virtual clock so simulated packet time cannot outrun the
thread pool's start continuation. The stop and backoff waits use the
injected clock. The probe calls the capture delegate directly, starts
no capture thread and never calls COM. See Microsoft's
[device recovery sequence](https://learn.microsoft.com/en-us/windows/win32/coreaudio/recovering-from-an-invalid-device-error),
[packet API](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudiocaptureclient-getbuffer)
and [virtual time guidance](https://learn.microsoft.com/en-us/dotnet/core/extensions/timeprovider-testing).

- The retry test covers 21,845 paths. For each of zero through three
  successful recoveries, choose one of four loss causes and one of four
  successful attempt positions. End normally or add one of four terminal
  losses. The expected attempt offsets are 0, 150, 550 and 1,550 ms from
  each loss. Compare events, stream ownership, attempts and time.
- Another 36 paths request stop during each nonzero backoff, across four
  causes and zero through two earlier recoveries. Every stop interrupted
  the wait without another open.
- In 21 tests the final data arrived at seven offsets through the
  two-second boundary, repeated one to three times. The packet clock
  reset each time. The 37-frame packet in the last wait reached both
  disk and the sink. A second stop was refused.
- The [lifetime test](Lifetime.cs) compiles the acquisition, error cleanup
  and disposal paths of `Stream` with tracked stand-ins for the enumerator,
  device, client, event handle, raw service reference and capture wrapper.
  Ten failure positions and one normal close each run with three error
  classes. All 33 ended with every modeled resource released once.
  The probe tracks explicit release calls. It does not execute
  [GetService](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudioclient-getservice)
  or validate native reference counts, the ABI, or the apartment.

The [composition root](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
uses this capture and coordinator. WinUI dispatch, actual Windows thread
priorities, hardware timing, physical disk failures and driver behavior
remain outside these checks. The probe's real-time limits guard against
a stuck harness. Device deadlines are advanced explicitly.

## Model and symbolic checks

[check.py](check.py) enumerates 1,052 orders on one owner after open
succeeds and before teardown completes. It includes startup, up to one
device and one writer failure, optional lock, release and cancellation.
If both user stop commands occur, release precedes cancel. Eighteen
orders lost all terminal notices and left the session recording. A
reference rule that remembers an early failure closes all 18. Controls
allow a cancelled session to restart or stop the same capture twice.

[prove.py](prove.py) checks ten integer obligations with Z3. The retry
rank counts the remaining reopen slots. A refused attempt consumes one
slot. A successful reopen followed by a new loss consumes the remainder
of that group. Three groups of four attempts allow at most 13 opens
including the initial one and 4,650 ms of scheduled backoff. The bound
excludes device calls and scheduling delay. Other checks cover the
ordering of terminal notices, the stall threshold and the exact deficit
for a packet offered after channel closure. Six negative controls cover
a replenished retry budget, a fourth recovery group, lost notifications,
late packet delivery and two late-open schedules.

In disposable copies, the tests detected reducing the rebuild limit,
skipping the last wait, ignoring stop during backoff, changing the access
error classification and omitting final stream disposal. Separate changes
dropped a device release, dropped a capture release or freed the client
first. The lifetime check detected all three.

## Reproduction

Run `./scripts/verify.sh`, or run the following from the root. The model
and .NET probe report failures for the cases above. The solver checks
pass. No device, service or API key is required.

```bash
python3 verification/reopen/check.py
python3 -m verification.reopen.probe
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.reopen.prove
```
