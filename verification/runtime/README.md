# Local model ownership and idle unloading

On Windows, changing the model during recognition can give a transcript
the wrong model ID. macOS now binds the model to each batch request.
The Windows runtime can also miss its only idle unload when the speech
detector is active.

The checks use temporary files, scripted model outputs and simulated
devices. They do not load a model or change the machine's GPU settings.

## Mac 0.4 offline loading

The [loader probe](offline.py) compiles the shipping ASR and CTC loader
functions, the live boosting branch and the Silero construction and
explicit download calls against [stand-ins](Offline.swift). It links
neither FluidAudio nor Core ML. A simulated repair records an attempted
fetch. The program opens no socket, reads no credentials and changes no
registry settings. Each automatic action has an explicit download control.

The 62 actions cover v3, Ultra, CTC and Silero with good, missing,
partial or damaged bundles and absent programs or weights.
The additional cases cover unexpected CTC
heads in both ASR variants, missing and corrupt tokenizers, and
cancellation in either ASR loader or live boosting. Seven mutations must
fail. Each ASR or CTC loader is replaced separately with a recovery
loader, each of the three layout checks is bypassed, an unchecked head is admitted,
and a failed tokenizer is allowed to abort live setup.

[Native tests](../../macos/JotCore/Tests/JotCoreTests/ParakeetOfflineVerificationTests.swift)
use the pinned library's layout and tokenizer checks in temporary
folders, preserve damaged files and verify plain batch fallback. One
scripted recording reaches the production ASR loader through a test
engine, then the coordinator and a reopened History database. A missing
model leaves a playable recording and no insertion. The [speech tests](../speech/README.md)
check the Silero availability gate against actual temporary files and
count loader calls. They include a truncated MIL program, repeated and
missing references, empty files, directory and parent references and a
nested partial download.

These are API and decision checks. They assume stable files between
validation and opening and cannot certify arbitrary damaged Core ML
bundles. On 2026-12-31 the installed v3 also loaded and transcribed both
generated utterances in the opt-in end-to-end test.

## Checking prepared models

The [opt-in test](../../macos/JotCore/Tests/JotCoreTests/ParakeetSeamProbeTests.swift)
reads a complete FluidAudio Models directory. It does not install or
repair any model. Prepare the following four subdirectories with
the compiled model bundles, vocabulary and tokenizer files.

| Directory | Model or revision tested on 2026-12-31 |
| --- | --- |
| `parakeet-tdt-0.6b-v3` | Installed [Parakeet v3](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) |
| `parakeet-ultra` | [Parakeet Ultra 95eaa59](https://huggingface.co/FluidInference/parakeet-ultra-coreml/tree/95eaa59a39d4394f047a4dc5cce480388a60d1b6) |
| `parakeet-ctc-110m-coreml` | [Word spotter accdafd](https://huggingface.co/FluidInference/parakeet-ctc-110m-coreml/tree/accdafd8cf8a2ff1cabe3c11e54416b405d409aa) |
| `silero-vad` | [Silero v6.2.1 b419383](https://huggingface.co/FluidInference/silero-vad-coreml/tree/b419383c55c110e2c9271fa6ee0ea83d03c70d96) |

```bash
JOT_OFFLINE_MODELS=/path/to/Models ./macos/scripts/test.sh \
  --filter ParakeetSeamProbeTests/testPreparedModelsRecognizeSpeechAndRejectSilenceOffline
```

In an isolated run with IP networking denied, both variants returned
the expected words with and without boosting. Silero distinguished the
synthetic sentence from silence across four alternating and repeated
inputs. The probe allows time for first-use Core ML compilation. The
separate deterministic tests exercise the normal 1.5-second limit.
This tests local loading and one short utterance. It cannot measure
the overall accuracy of word spotting or speech detection.

## History can name the wrong model on Windows

1. Select model A and retry a recording from History.
2. Once the decoder has received A, select B. Let A return the words.
3. Reindex History and inspect the row's session metadata. The words are
   from A, but the model ID says B.

The [Windows service](../../windows/src/WhisperJot.Core/Transcription/EngineTranscriptionService.cs)
reads the model ID after recognition. The [Windows engine](../../windows/src/WhisperJot.Core/Transcription/Gguf/LocalModelEngine.cs)
chooses the model before the run. A switch between these two reads can
change the label without changing which model processed the recording.

Before the Mac fix, both platforms reproduced eight mismatches in twelve
cases. All four unchanged controls kept the correct ID. Removing the
selection gave the fallback ID `gguf` on Mac and `none` on Windows.
The original words, provider and partial flag survived.

The [Swift service](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineTranscriptionService.swift)
now binds the GGUF artifact or Parakeet variant once per request. Decoding,
automatic retries and History all use that selection. A subsequent request
reads Settings again. The [Swift fixture](../../macos/JotCore/Tests/JotCoreTests/ModelIdentityVerificationTests.swift)
uses the production request binding and changes Settings during scripted
inference. It covers twelve GGUF cases (two starting models, either model
or no selection at completion, partial or complete text) and all four
Parakeet variant pairs. These tests run in the regular Mac suite.
The [C# fixture](../../windows/tests/WhisperJot.Core.Tests/Transcription/ModelIdentityVerificationTests.cs)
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
pointers and scripts native load, run and result access. The probe omits
the unused static turn scheduler. [LocalTurnTests](../../macos/JotCore/Tests/JotCoreTests/LocalTurnTests.swift)
check admission separately. The actor is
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
state exploration and Windows checks still report the two findings.
The Mac actor probe and Mac identity tests should pass.

```bash
python3 verification/runtime/check.py
python3 verification/runtime/mac.py
python3 verification/runtime/windows.py
./macos/scripts/test.sh --filter 'ModelIdentityVerificationTests|ParakeetOfflineVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*ModelIdentityVerificationTests' --minimum-expected-tests 1)
```
