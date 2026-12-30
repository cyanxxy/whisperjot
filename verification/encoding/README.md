# Encoding and upload limits

Four discrepancies reproduced with synthetic audio and isolated transports.
The Mac tests found a short FLAC failure and an incorrect duration at the
alternate WAV rate. Windows tests found a request larger than the local
Gemini ceiling and an OpenRouter format mismatch when the model changes.

## Windows Gemini request size

The [preflight check](../../windows/src/WhisperJot.Core/Transcription/AudioLimits.cs)
counts the base64 characters and reserves 65,536 bytes for the remaining
JSON. The [request builder](../../windows/src/WhisperJot.Core/Transcription/GeminiClient.cs)
passes the base64 string to System.Text.Json. The default encoder in the
tested build writes each plus sign as a six-byte escape. The increase
can exceed the reserve by more than a megabyte.

The [Windows replay](../../windows/tests/WhisperJot.Core.Tests/Transcription/EncodingVerificationTests.cs)
encodes 450 seconds of deterministic, poorly compressible 16 kHz mono
samples. The local check succeeds and the in-memory HTTP handler receives
the following body.

| Measurement | Bytes |
| --- | ---: |
| FLAC | 14,417,496 |
| Unescaped base64 | 19,223,328 |
| Five extra bytes for each of 299,649 plus signs | 1,498,245 |
| Other JSON | 169 |
| Actual request | 20,721,742 |

Decoding the JSON field restored the exact FLAC. The problem is the
size of the wire representation. The app uses a 20,000,000-byte limit,
consistent with the total inline request guidance in the
[Gemini audio guide](https://ai.google.dev/gemini-api/docs/audio#inline-audio).
This test checks the app's own limit. It does not show how a particular
live endpoint would respond.

## A Windows OpenRouter model switch can change the required format

[The service wiring](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
supplies separate per-use model readers to the encoder and the engine.
[OpenRouterEncoder and OpenRouterEngine](../../windows/src/WhisperJot.Core/Transcription/OpenRouterEngine.cs)
consult them on opposite sides of an asynchronous encoding step. The app
chooses FLAC for Google models and WAV for other models.

Start with a Google model, encode the recording and switch to another
family before sending. The multipart body now names the new model but
carries FLAC. The reverse transition carries WAV to a Google model.
All four cross-family changes in the nine ordered pairs of three models
produced a mismatch. The same-model and same-family controls agreed.
Both encodings retained the original samples in all nine requests. This
checks the app's format-selection rule without assuming that a vendor
will reject the other format.

## Short Mac FLACs can contain no audio

[FLACEncoder](../../macos/JotCore/Sources/TranscriptionClient/FLACEncoder.swift)
can return normally for a nonempty frame range even though the resulting
file contains only 42 bytes. In the failing examples the first four bytes
were zero instead of the FLAC signature. Neither AVAudioFile nor a separate
FFmpeg check of the short fixture could recover samples.

Of 96 ranges over eight start offsets, all 48 at lengths 1, 2, 4,095,
4,096, 4,097 and 4,607 returned no FLAC frames. The 48 at lengths 4,608,
4,609, 6,400, 65,535, 65,536 and 65,537 round-tripped exactly. These are
observations of the encoder and OS on the tested Mac.

The [Swift test](../../macos/JotCore/Tests/JotCoreTests/EncodingVerificationTests.swift)
also exercises a reachable caller. Start with a previous run's recorded
session and an intact CAF. Run [launch recovery](../../macos/JotCore/Sources/HistoryStore/RecoveryScanner.swift)
with a scripted Gemini service. The requests for 4,096 and 4,607 samples
each contained only 42 bytes of encoded audio. At 4,608 and 6,400 samples
every sample arrived. The original CAF remained intact with retention
set to Forever. Normal dictations shorter than 6,400 samples are already
filtered before upload. Recovery can reach the encoder without that check.

## Mac WAV duration at 24 kHz

[WAVEncoder](../../macos/JotCore/Sources/TranscriptionClient/Meta/WAVEncoder.swift)
accepts both 16 kHz and 24 kHz. The [Meta client](../../macos/JotCore/Sources/TranscriptionClient/Meta/MetaClient.swift)
now passes the encoded WAV to the [duration helper](../../macos/JotCore/Sources/TranscriptionClient/AudioLimits.swift).
It reads the little-endian sample rate at byte 24 of the encoder's fixed
44-byte header and divides the actual payload size by two bytes per frame
and the sample rate. The previous 16 kHz assumption counted 401 seconds
at 24 kHz as 601.5 seconds. Normal microphone capture uses 16 kHz.

The [Swift regression test](../../macos/JotCore/Tests/JotCoreTests/EncodingVerificationTests.swift)
checks 400, 401 and 600 seconds at both rates, plus one frame past ten
minutes. All fixtures fit the separate upload budget. Only the extra
frame should trigger the duration limit. This calculation assumes the
app's canonical mono PCM16 layout and does not parse arbitrary RIFF chunks.

## Evidence and bounds

[prove.py](prove.py) checks 48 symbolic obligations. Four negative controls
break a predictor coefficient, a partition boundary, the split seam and
base64 rounding. The [FLAC specification](https://www.rfc-editor.org/rfc/rfc9639.html)
and [base64 rules](https://www.rfc-editor.org/rfc/rfc4648.html#section-4)
supply the format conventions. The checked arithmetic includes the following.

- All five Windows fixed predictors reconstruct the input from signed
  16-bit history and fit signed 32-bit residuals. Signed folding inverts
  both signs. The Rice quotient and remainder recover the folded value
  for parameters 0 through 14. For partition orders zero through four,
  every residual index belongs to exactly one nonempty partition under
  the encoder's divisibility and warm-up constraints.
- Under the Windows block size and predictor cost selection, aligned
  sample storage is bounded by verbatim data plus the subframe header.
  At ten minutes the frame number needs at most three coded bytes. With
  at most 13 overhead bytes per frame the Windows FLAC and canonical WAV
  both fit the app's 25 MiB multipart budget.
- At 16 kHz a valid Mac quiet cut produces two nonempty parts of at most
  305 seconds each for inputs up to ten minutes. Every sample index is
  in exactly one part. This is a sample-count bound, not an AVFoundation
  compression guarantee.
- The base64 preflight permits at most 14,950,848 audio bytes. The JSON
  model distinguishes the preflight from the final escaped size. It also
  checks the OpenRouter family decision. For both Mac WAV rates the
  combined duration and byte checks admit exactly the frame counts
  through ten minutes.

The Windows tests use the repository's [independent decoder](../../windows/tests/WhisperJot.Core.Tests/Transcription/FlacEncoderTests.cs)
for all 4,096 final-block lengths with one dangling byte, plus six input
patterns at 23 buffer and partition boundaries. The Mac ten-minute fixture
contains one silent 100 ms window near the midpoint. The real
[Gemini service](../../macos/JotCore/Sources/TranscriptionClient/GeminiTranscriptionService.swift)
split there, produced two requests below the limit and joined their
scripted answers in order. Decoding the two parts reproduced all
9,600,000 samples. Both multipart builders also preserved header order,
a non-ASCII field, binary content and final delimiters in 44 cases each.

These checks assume the documented sample format and bounded inputs.
They do not prove general codec compatibility, all possible JSON field
sizes, every model and provider configuration, network delivery, vendor
recognition or every OS version. No provider request left the fixtures.

## Reproduction

Run `./scripts/verify.sh`, or run each command below from the root. The
symbolic checks should pass. The Mac WAV checks cover the corrected duration calculation.
The other discrepancies above have separate implementation checks.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.encoding.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter EncodingVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*EncodingVerificationTests' --minimum-expected-tests 5)
```
