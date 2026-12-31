# Speech detection, second attempts and History

## Mac 0.4 detector readiness

The [bounded model](prove.py) checks 960 orders for two callers, one
load result, two deadlines and two cancellations. Each caller settles
at the earliest applicable event. Three mutations expose waiting again
after timeout, admitting a cancelled caller or cancelling the shared
load. Three Z3 properties check verdicts at a decisive chunk, assuming
prior scores were valid and quiet. Controls expose truncated reads
and unchecked probabilities on either side of the valid range.

The [Swift replays](../../macos/JotCore/Tests/JotCoreTests/SpeechDecisionVerificationTests.swift)
hold the model load open, exercise live and batch delivery, and truncate
a synthetic CAF during a real read. [Scan tests](../../macos/JotCore/Tests/JotCoreTests/SpeechGateTests.swift)
cover invalid model values and cancellation at chunk boundaries.
No microphone, downloaded model or server is needed. The tests do not
bound Core ML execution or assess model accuracy.

## Historical batch findings

**Mac update, 2026-12-28.** The 600 ms behavior and Z3 model below
describe the original findings. The current [Mac Lean proofs and Swift
replays](../dictation/README.md#second-attempts-and-recording-retention)
check the 500 ms rule and preservation of evidence from the detector
and the language check. Run `./scripts/verify-dictation.sh` for that path.

An empty answer can cost the user the only copy of their recording.
[The reliability guide](../../docs/design/product-reliability.md) calls for
a second chance and a retryable History entry when at least half a second
of speech gets no answer (F9a). It also calls for keeping the recording
after repeated answers in an unexpected writing system (F27). Two paths
through both cores violate those expectations.

## Half a second of speech

1. Supply 8,000 frames at 16 kHz, with substantial energy throughout.
   Have the speech detector report speech.
2. Return whitespace from a service that can give a different answer on
   retry. Arrange for the second request to return usable words.
3. Both apps make only the first request. They finish as silent, remove
   the recording folder and leave no History row, even after reindexing.

At 9,599 frames this still happens. At 9,600 frames both apps ask again
and insert the recovered words. If the second answer is also empty, they
keep the recording as a visible validation failure in this loud case.
If the second request fails offline, they queue it. A deterministic local
model skips the second attempt by design, but its recording also disappears
below 9,600 frames.

The [Swift second chance](../../macos/JotCore/Sources/TranscriptionClient/GeminiTranscriptionService.swift)
and [C# second chance](../../windows/src/WhisperJot.Core/Transcription/TranscriptionRetry.cs)
both start at 600 ms. The [Swift coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
and [C# coordinator](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs)
independently use the same time cutoff for deletion on an empty result.
Changing the resend threshold alone would leave the deletion path in place
after two empty answers.

The direct tests call the production retry functions at every frame count
from 8,000 through 9,601 inclusive, with whitespace and a rejected script
as the two primary answers. Each of the 1,600 lengths from 8,000 through
9,599 missed the second attempt for both answers on both platforms. This
sweep tests the retry decision. The file deletion checks below use selected
boundary lengths.

## Quiet audio with no room estimate

At 9,600 frames a separate loss occurs even with two attempts. Give the
coordinator a measured peak below 0.06 and fewer than eight level readings,
so it has no room estimate. Both apps proceed to recognition. A positive
detector verdict permits the request. If both answers are empty, neither
coordinator retains that positive evidence when deciding whether to delete
the recording. They treat the quiet peak as enough to discard it.

A second example uses an undecided detector and English as the only selected
language. Both requests return Bengali text. Language validation rejects
both answers, maps them to the same empty-result error, and the same quiet
recording is deleted. This conflicts with F27 even without assuming that
a detector can identify such quiet speech. A usable second answer on the
same input succeeds. Neither case inserts the rejected text.

The [Mac gate](../../macos/JotCore/Sources/TranscriptionClient/SpeechGate.swift)
and [Windows gate](../../windows/src/WhisperJot.Core/Transcription/Gguf/SpeechGate.cs)
only block on an explicit negative verdict. Positive and undecided verdicts
both delegate to the wrapped service. The coordinator receives an error
without the distinction between those verdicts or the type of rejected text.

## What the checks establish

[prove.py](prove.py) asks Z3 to check 16 obligations in a hand translation
of the batch path. They include the energy filters, detector routing, answer
classification, second attempt, terminal outcomes and noise-floor rank.
Two controls must produce counterexamples when unmeasured audio is
discarded or a resend error is ignored. Two further witnesses demonstrate
the losses above.

For any nonnegative integer frame count in this model, given a primary
request that returned an unusable answer, a non-deterministic engine and
at least 8,000 frames, the missed resend region ends at 9,599 frames.
For an empty result on a sent clip at or above 9,600 frames, the modeled
deletion rule holds exactly for a measured quiet peak with no room estimate.
With a room estimate, either the clip was already filtered before sending
or its energy rose enough to prevent that deletion. A low signal-to-noise
ratio can produce a separate `tooNoisy` failure with audio retained.

The model assumes sequential batch processing, a stable session, working
storage, successful conversion and an initial engine response. It uses
integer frame positions and predicates on computed levels. The quiet
peak predicate implies a level below −40 dBFS. The proof does not cover
floating-point implementations of the meter, model accuracy, hardware
capture, live sessions, crash consistency or actual service behavior.

### Implementation checks

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/SpeechDecisionVerificationTests.swift)
and [Windows Core tests](../../windows/tests/WhisperJot.Core.Tests/Transcription/SpeechDecisionVerificationTests.cs)
replay [44 shared cases](cases.py) with synthetic 16-bit samples, real CAF
or PCM files, a scripted speech detector and engine, production services,
the session coordinator and a temporary SQLite index. The scripted verdict
is an input to the test. The app does not measure a duration of speech from
that Boolean. No actual person, microphone or remote service is involved.

| Check | Result per core |
| --- | --- |
| 44 recording scenarios | The same 16 failed on each core. Fourteen were below 600 ms and two were quiet 600 ms cases. All 16 ended silently with zero visible rows and no recording. |
| 3,204 direct second-chance decisions | 3,200 missed resends. The four at or above 9,600 frames returned trimmed text with the partial flag intact. |
| Rolling energy estimate | All 1,024 binary ten-level sequences with an eight-reading window, then a 1,201-reading increasing stream through the default 600-reading window. Both retained the session peak and selected the expected floor. |

The full recording cases check detector and engine call counts, insertion,
file content if kept, terminal disposition and History before and after a
rebuild. The three Mac cases with loud input and a successful scripted
second response at 8,000, 9,599 and 9,600 frames use the real audio engine
and a scripted microphone. The remaining cases inject the capture summary.
The Windows harness writes the PCM master with the production writer and
uses its duration and peak. No retention sweep runs. The tests exercise
the immediate discard path with ordinary storage.

The Mac scan also checks all 360 combinations of one to four probability
values just below, equal to or just above 0.4 and a final chunk of 1, 4,095
or 4,096 samples. It checks every consumed sample position, first hit and
maximum probability, using the real scan with a scripted probability source.

## Reproduction

Run `./scripts/verify.sh` from the repository root. To isolate the speech
checks, run each command below. The symbolic checks should pass. The
implementation checks currently report the lost recordings and retries.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.speech.prove
export JOT_SPEECH_CASES="$(python3 verification/speech/cases.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'SpeechDecisionVerificationTests|SpeechScanVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*SpeechDecisionVerificationTests' --minimum-expected-tests 4)
```
