# Provider contract checks

The [specs](../../docs/design/transcription/README.md) describe
fixes against `fec7e480b8ecdd5f455a983fe11ccff77fb44659`. The cloud tests
exercise the two real clients with synthetic input and scripted replies.
No microphone, credentials or model service is required. The TinyASR probe
exercises the upstream decoder directly, independently of the app.

## Gemini and OpenRouter

Run the Mac checks from the repository root with dependencies restored.
Do not run another Swift suite at the same time. The selection test restores
the prior model override. The tests never write shared vectors.

```bash
./macos/scripts/test.sh --filter 'ProviderContractVerificationTests|GeminiBatchContractTests|OpenRouterPolicyTests|TranscriptionTargetTests'
```

The [Mac contract tests](../../macos/JotCore/Tests/JotCoreTests/ProviderContractVerificationTests.swift)
also run in the regular suite. On the **pre-fix baseline** on 2026-12-30,
these tests reported 21 failed assertions in 13 tests. A separate local
Windows audit reported 19 failures and 3 passes in 22 cases. The counts
group inputs differently and can include multiple examples of one defect.
The Windows observations below are historical.

| Spec | Input and observation on the audited code |
| --- | --- |
| G1 | Both completed a malformed output. Missing text became silence, and a bad second part left a seemingly complete prefix. |
| G2 | Both mapped three distinct 429 codes to authentication when the message mentioned the API key. |
| G3 | Swift treated a numeric SMART final as clearing the text and an in-progress turn as complete. |
| G4 | The Windows cleanup pass removed “today” on a token limit and kept a thought prefix on a normal stop. |
| G6 | With the key lookup returning no value, both Gemini clients handed the audio to the scripted transport before receiving 401. |
| G10 | HTML with HTTP 200 validated a Gemini key on both platforms. A model listing is the positive control. |
| O1 | The Mac request's model changed after a Settings edit. The existing Windows replay below checks the actual upload. |
| O2 | Both accepted management credentials, a legacy management flag, HTML and a 401 error object, all under HTTP 200. |
| O5 | Both interpreted one invalid keyterm as lack of support for every keyterm. Under persistent 413 and 415, one language and a term triggered four uploads each on both platforms. |
| O6 | Both Advanced validators permitted a batch-only variant. Keep a separate saved-selection test when fixing this. |
| O7 | Both returned a duplicate. With one valid model and null, only Windows retained the valid entry. |
| OpenRouter HTTP boundary | Both accepted text beside a non-null error. This is a defensive test of a synthetic response. |

Other existing checks reproduced these failures in Windows Core in
`./scripts/verify.sh`. Use the linked reproduction commands for isolation.

| Existing checks | Observed result |
| --- | --- |
| [Encoding](../encoding/README.md#reproduction) | A 450-second fixture reached 20,721,742 serialized bytes. Four of nine model switches disagreed with the format rule. |
| [Continuation](../continuation/README.md#reproduction) and [timing](../timing/README.md#reproduction) | A retry exceeded the remaining budget, a decomposed accent altered spacing, and a late wake still allowed a send. |
| [Hints](../hints/README.md#reproduction) | A media refusal led to six uploads and a daily quota with a short delay led to two. All 15 unmapped locale subsets repeated a request or lost Smart mode in the respective groups. |
| [Cleanup](../text/README.md) | The scripted answers changed all 56 unequal numeric pairs and lost negations in 24 of 54 cases including controls. This measures gate behavior on adversarial answers, not model accuracy. |

These observations establish what the clients do with the given inputs.
They do not measure how often a provider returns a particular reply.
When a fix ships, move the corresponding cases into the ordinary suites.
Keep the explicit controls and generate any changed shared behavior from Swift.

## Windows implementation checks

The [provider contract cases](../../windows/tests/WhisperJot.Core.Tests/Transcription/ProviderContractVerificationTests.cs)
use a scripted HTTP handler. The [destination cases](../../windows/tests/WhisperJot.Core.Tests/Session/DestinationTests.cs)
drive key-down, release, loss of connectivity, restoration and shutdown
with a simulated input device. The [retry cases](../../windows/tests/WhisperJot.Core.Tests/History/TranscriptionTargetTests.cs)
reopen temporary History files, change destinations and credentials, and
exercise server deadlines with a virtual clock. The
[split recording cases](../../windows/tests/WhisperJot.Core.Tests/Transcription/GeminiSplitTests.cs)
compare the decoded parts with all 9,600,000 input samples in a ten-minute
recording. None requires a live service, microphone or user credential.

These scenarios cover the portable pipeline. Hardware, interactive WinUI
and native credential storage require separate Windows verification.

## Mac implementation checks

Run `./scripts/test.sh macos`. The normal suite tests captured destinations,
model changes, malformed replies, authentication changes, retry deadlines,
download integrity, cancellation and synthetic decoder output. The
[selection tests](../../macos/JotCore/Tests/JotCoreTests/TranscriptionTargetTests.swift)
also check the old GGUF settings reader, mixed pack choices, recovery
after an interrupted request, and the exact instant a server allows retry.
`./scripts/verify-dictation.sh` includes the provider suites and replays
the larger generated sets for the Mac. Run the two commands sequentially.

The [Mac 0.4 destination checks](../../docs/design/macos-0.4/azure.md)
compare saved choices with the [shared Azure fixture](../../shared/vectors/microsoft-destinations.json).
Swift and C# both replay case, whitespace, invalid and missing resources,
legacy rows and changed targets. A scripted microphone and an intercepted
endpoint exercise a switch before Live setup, a switch before batch
fallback and an offline recording across relaunch. Separate checks use
the actual multipart adapters with both language and Dictionary hints.

[authorization.py](authorization.py) uses symbolic target identities and
credential generations. Nine properties check admission, ownership and
the nested hint retry limit. Six deliberate faults must yield witnesses.
These proofs assume that the intercepted request is what the client
hands to the transport. They do not model vendor-side routing.

## TinyASR on Apple silicon

The [probe](tinyasr.c) uses the [runtime and model pins](../../docs/design/transcription/telegram.md).
It needs Git, a C compiler and a Rust 2024 toolchain. The run used Rust 1.96.0.
The optional speech test also needs Python 3 and the matching local macOS
Samantha voice. There is no model download during the check.

### One-time preparation with network access

Run in a new temporary directory from the repository root. This fetches
the library sources and three compressed files, about 71 MB of model data.

```bash
assets="$(mktemp -d)"
runtime=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
weights=0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239
git init -q "$assets/tinyasr"
(
  set -e
  cd "$assets/tinyasr"
  git remote add origin https://github.com/dkaraush/tinyasr.git
  git fetch --depth=1 --filter=blob:none origin "$runtime"
  git sparse-checkout init --cone
  git sparse-checkout set src include
  git checkout --detach FETCH_HEAD
)
for file in en-ru-uk.tzf.gz fa.tzf.gz silero_vad.onnx.gz; do
  curl -fsSL "https://huggingface.co/TelegramMessenger/TinyASR/resolve/$weights/models/$file" \
    -o "$assets/$file"
done
```

### Offline runs

```bash
./verification/transcription/tinyasr.sh "$assets/tinyasr" "$assets"
./verification/transcription/tinyasr.sh "$assets/tinyasr" "$assets" --speech
```

For the Swift integration test, first build the library with
`./macos/scripts/build-tinyasr.sh "$assets/tinyasr"`. Then run the
following command by itself.

```bash
./verification/transcription/tinyasr.sh "$assets/tinyasr" "$assets" --swift
```

This includes the C checks, generates a PCM16 CAF for the Swift reader
and runs the native ten-minute replay twice. The short dictation test
serves the real compressed files from the local fixture directory,
exercises the installer, routes a simulated microphone through the
coordinator, checks the inserted text and History, then removes the pack.
All installation writes go to a temporary root.

Both native pilot packs passed. The [runner](tinyasr.sh) checks compressed and expanded
lengths and digests, builds the pinned source in a fresh directory, checks
API version 10 and loads two packs with Silero. Each pack rejected four
invalid language inputs. A one-byte substitution at the same file size
failed the digest check before native loading.

The four valid languages produced no words on 16,001 zeros. After the
final drain, progress was 25/26. The last sample adds a padded frame to
the duration without advancing the silent position. Waiting for progress
to reach one would hang. Stop when `tinyasr_file_next` returns NULL after
`tinyasr_file_finish`.

The [speech fixture](speech.py) checks the source PCM digest before
building a ten-minute track of 9,600,000 mono Float32 samples at 16 kHz.
A different local voice fails the fixture precondition. The same English
sentence starts at 0, 63 and 539 seconds and ends the track on its fourth
occurrence. Two decodes at 16,000 samples per push must emit identical
word arrays and times, with the last utterance delivered only after
finish. This exercises silence gaps and flushing. It does not evaluate
general recognition quality or Windows support.
