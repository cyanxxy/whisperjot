# Local model ownership and idle unloading

A setting changed during recognition can give a transcript the wrong
model ID on either platform. The Windows runtime can also miss its only
idle unload when the speech detector is active.

The checks use temporary files, scripted model outputs and simulated
devices. They do not load a model or change the machine's GPU settings.

## History can name the wrong model

1. Select model A and retry a recording from History.
2. Once the decoder has received A, select B. Let A return the words.
3. Reindex History and inspect the row's session metadata. The words are
   from A, but the model ID says B.

The [Swift service](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineTranscriptionService.swift)
and [Windows service](../../windows/src/WhisperJot.Core/Transcription/EngineTranscriptionService.cs)
read the engine's model ID when building the result, after awaiting
recognition. The [Mac engine](../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFEngine.swift)
and [Windows engine](../../windows/src/WhisperJot.Core/Transcription/Gguf/LocalModelEngine.cs)
choose a model before the run. Their ID properties ask for the current
selection again. A switch between these two reads can change the label
without changing which model actually processed the recording.

Each native test uses two starting models, a final choice of either
model or no selection, and partial or complete text. All four unchanged
controls kept the right ID. All eight switches or removals recorded the
wrong ID. Removing the selection gave the fallback ID `gguf` on Mac and
`none` on Windows. The original words, provider and partial flag survived.
This is a metadata problem. It does not show a transfer to another service.

The [Swift fixture](../../macos/JotCore/Tests/JotCoreTests/ModelIdentityVerificationTests.swift)
uses the real GGUFEngine ID property and scripts the model selection
inside the engine request. The [C# fixture](../../windows/tests/WhisperJot.Core.Tests/Transcription/ModelIdentityVerificationTests.cs)
uses LocalModelEngine with a scripted runtime behind it. Both use the
production service, retry queue, session metadata and SQLite index.

## Windows can miss the idle deadline

Prewarm a model with a five-minute idle limit. Advance a virtual clock to
one tick before the deadline, then enter speech detection. Deliver the
timer callback before detection returns. The model stays loaded even
after a further day without activity.

The [Windows runtime](../../windows/src/WhisperJot.Platform.Windows/GgufRuntime.cs)
uses a one-shot timer. Its callback tries to acquire the runtime gate and
returns if another operation owns it. Transcription and prewarming restart
the timer on exit. Detection releases the gate without restarting it.
No further timer callback is scheduled in this trace. The model can still
be released by other activity, an explicit unload or disposal.

The [C# runtime tests](RuntimeTests.cs) reproduce this with Auto, GPU
and CPU preferences. The three controls where detection finishes before
the timer unload the model normally. A timer delivered while transcription
holds the gate also leaves the active session alone, and transcription
rearms the timer on completion. Setting the idle limit to zero keeps the
model resident as intended.

## State models and implementation checks

[check.py](check.py) explores 24 Windows runtime states and 110 edges.
The state includes which of two models is resident, who owns the gate,
whether idle unloading is enabled and whether its timer is armed.
The quiescent invariant requires a resident model with a positive idle
setting to have an armed timer. The counterexample is prewarm, detection,
timer delivery, detection completion. Rearming after detection removes the
counterexample in this model. Disregarding a busy gate instead produces
a release during active use.

A second graph has 21 states and 44 edges. It explores a selection change
before, during or after a single decode, up to recording its metadata.
Recording the identity captured for the run eliminates all mismatches in
this model. The real implementation tests retain the correct identity as
their expectation.

### Runtime probes

The [pinned transcribe.cpp header](https://github.com/handy-computer/transcribe.cpp/blob/af4ea6d44ebf23ab6b70b6d698b8bb50d2ec3982/include/transcribe.h)
defines the library's session ownership and status contract. The checks
focus on what the host does with a returned status. They use distinct
earlier and current results and track reads, opens and frees.

| Check | Coverage |
| --- | --- |
| [Mac actor](mac.py) | Compile the GGUF-enabled actor with the production LongClip implementation. Run all 2,401 length-four sequences over prewarming A or B, decoding A or B, explicit unload, immediate idle expiry and a long idle limit. Check residency, exact load and free counts and the returned text. |
| [Mac result handling](Device.swift) | 42 combinations of status and empty or nonempty text. Two load failures, GPU failure followed by CPU recovery and switching to another model. The simulated backend sequence was Metal, CPU, CPU. The CPU flag lasts across model changes. The intended scope is unclear, so this is recorded as behavior. |
| [Windows device selection](windows.py) | 72 combinations of preference, crash marker, GPU availability, load refusal and saved failure. Test stale prewarm refusal, cache reuse, switching and unloading. The integrated GPU comparison checks 30 combinations around 300 ms, including unavailable CPU timing and explicit GPU selection. |
| [Windows decode and cancellation](RuntimeTests.cs) | 44 status and text combinations, eight language and GPU recovery cases, and eight schedules combining cancellation with a queued prewarm or unload. Pending work waited for the active piece and cancelled runs skipped later pieces. |

[Device.swift](Device.swift) substitutes integer session identities for
pointers and scripts native load, run and result access. The actor is
fresh for each trace. [Devices.cs](Devices.cs) replaces native registration,
open, inference, speech detection, release and device enumeration with
managed records. The Windows probe preserves the semaphore, timer,
status interpretation, GPU policy and temporary on-disk crash and health
records. It substitutes measured durations in the integrated-device
comparison. It never writes process environment variables.

The models assume serialized admission, successful storage and ordinary
completion unless a specific failure is scripted. They omit native ABI
layout, hardware performance, effects of a real driver crash, process
termination during device initialization, library-managed memory and
inference fidelity. The tests do not establish that the real GPU driver
or speech detector exhibits the modeled timing on a particular machine.

## Reproduction

Run `./scripts/verify.sh`, or run each command below from the root. The
state exploration, Windows runtime and model identity checks currently
report the two findings. The Mac actor probe should pass.

```bash
python3 verification/runtime/check.py
python3 verification/runtime/mac.py
python3 verification/runtime/windows.py
JOT_VERIFY=1 ./macos/scripts/test.sh --filter ModelIdentityVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*ModelIdentityVerificationTests' --minimum-expected-tests 1)
```
