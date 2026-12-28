# Gemini language hints, Dictionary terms and retries

**Mac update, 2026-12-28.** The original findings below predate the
[Mac lifecycle suite](../lifecycle/README.md#uploads-and-transcription).
Gemini on Mac now stops on HTTP 415 and daily quota, including a zero-delay
retry hint. The checks place each refusal at all six vocabulary and language
profiles. Language selection stays fixed across parts of one recording.

## Original observations

Changing a request can rescue a dictation after a service rejects a hint.
A retry should change the rejected part, preserve working Dictionary terms
and keep the same language policy throughout the recording. The following
checks run both batch services against scripted replies. They use no live
credentials or network service.

[The other cloud services](../replies/README.md) have separate checks
for response integrity, status mapping and repeated media refusals.

## Unsupported audio gets sent six times

Choose word-for-word transcription, English, one Dictionary term and
one distinct screen term. Return HTTP 415 with `unsupported_media_type`
for each request. The [Mac service](../../macos/JotCore/Sources/TranscriptionClient/GeminiTranscriptionService.swift)
and [Windows service](../../windows/src/WhisperJot.Core/Transcription/GeminiTranscriptionService.cs)
both upload six times before reporting a bad request.

| Attempts | Vocabulary | Language |
| --- | --- | --- |
| 1 and 2 | Dictionary plus window | English, then automatic |
| 3 and 4 | Dictionary only | English, then automatic |
| 5 and 6 | None | English, then automatic |

The clients classify 415 as a bad request. The outer handlers treat that
classification like a rejected hint. The format and audio are the same in
every request. Removing a hint cannot fix unsupported audio.

## Windows can retry without changing anything

The [language catalogue](../../shared/vectors/spoken-languages.json)
offers 64 choices. Both clients map 60 of them to Gemini locales. Welsh
(`cy`), Sinhala (`si`), Tamil (`ta`) and Urdu (`ur`) have no mapping.
The [Transcribe guide](https://aistudio.google.com/docs/transcribe#supported-languages)
describes the locale hints and automatic detection. Checked 2026-12-26.
A missing mapping says nothing about automatic recognition quality.

1. Choose any nonempty subset of those four languages with no other
   language. Turn off smart transcription and use no vocabulary.
2. Reject the first request with HTTP 400. It carried no language hint.
3. [Windows](../../windows/src/WhisperJot.Core/Transcription/SpokenLanguages.cs)
   sees a nonempty preference list and retries. The
   [request builder](../../windows/src/WhisperJot.Core/Transcription/GeminiClient.cs)
   removes the unsupported codes both times. All 15 pairs of request bodies
   were byte-for-byte identical. The Mac filters before deciding to retry
   and sends just one request.

## Windows can change mode without supplying a language

With those same 15 settings, turn on smart transcription. Let the first
reply be empty and the second contain usable words. The Swift service
stays in smart mode because there is no usable language to supply.
Windows switches to verbatim on the second request and supplies no hint.
It loses the user's formatting choice without the language guidance that
motivated the change. The comparison uses the Swift behavior as the
cross-platform reference. Both services switch to verbatim when English
and Persian are available.

## Changing settings can replace the second half of a Mac transcript

The [ten-minute fixture](../../macos/JotCore/Tests/JotCoreTests/EncodingVerificationTests.swift)
forces a split into two actual FLAC requests. Start with Bengali selected.
With unchanged preferences, the two scripted replies produce `start না`.
Change to English as the first upload begins. The second part now rejects
the same Bengali answer, asks a third time and returns `start replacement`.

The service takes its list of request languages once, but calls
[DictationContext.accepts](../../macos/JotCore/Sources/SessionCoordinator/Services.swift)
for each part. That predicate reads settings again. The test changes the
preference through the public setter in the injected request callback.
It does not automate the settings window.

## Conditional risk from a daily quota with a short wait

[Google's error guide](https://aistudio.google.com/docs/api-errors)
distinguishes per-minute limits from daily quota exhaustion. The app's
[reliability rule F5](../../docs/design/product-reliability.md) calls for
retrying transient limits. The [Mac transport](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
and Windows `GeminiClient.PostAsync` both consider a 429 delay before
classifying the reason. A scripted `quota_exceeded` with a zero-second
`retryDelay` causes two uploads before either service reports daily quota
exhaustion. The codes are documented. Whether the service actually sends
this combination of fields is unknown.

## Request bound

Both clients reached **180 HTTP attempts for one audio segment**. This
worst-case script depends on fast responses that keep the deadline open
for the first four rounds of each interaction. The [timed Windows
replay](../timing/README.md#how-long-can-retries-take) measures what
happens when the fifth round is slow.

| Decision from outermost to innermost | Maximum choices | Source |
| --- | ---: | --- |
| Initial pass, silent retry, second chance | 3 | [Swift retry](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift) and [C# retry](../../windows/src/WhisperJot.Core/Transcription/TranscriptionRetry.cs) |
| Both term sources, Dictionary only, neither | 3 | Both Gemini services |
| Language hints present or removed | 2 | [Swift](../../macos/JotCore/Sources/TranscriptionClient/SpokenLanguages.swift) and [C#](../../windows/src/WhisperJot.Core/Transcription/SpokenLanguages.cs) |
| Initial decode and four resumptions | 5 | [Continuation checks](../continuation/README.md) |
| Upload and one retry on HTTP 429 | 2 | Both Gemini transports |

[The proof](prove.py) assigns each position an integer from 0 to 179.
Every permitted resend strictly increases that integer, including when
inner counters restart. The argument counts calls by the clients. It
excludes redirects, lower network layers, History retries, another audio
part, cleanup and another dictation.

[The witness](cases.py) gives each round a zero-delay throttle followed by
a reply. Each decode produces four empty resumable replies. At the fifth
round, the first five hint profiles get refusals. The sixth receives
HTTP 503 in pass one, an empty completion in pass two and usable words in
pass three. Empty prefixes prevent a partial result from ending the
interaction early. Both clients return `heard` after 180 attempts.

## Evidence and limits

Nineteen Z3 checks cover the position bound, distinct profiles, suppression
and language selection. The language model reads both production tables
and uses one Boolean per catalogue entry. It checks all subsets under
ordinary set membership. Preference ordering, repeated codes and free-form
values outside the picker are excluded. Five negative controls cover an
extra inline retry, an extra outer pass, a duplicated profile, premature
suppression and using raw preferences to infer that a hint was sent.

The [Swift](../../macos/JotCore/Tests/JotCoreTests/HintVerificationTests.swift)
and [C#](../../windows/tests/WhisperJot.Core.Tests/Transcription/HintVerificationTests.cs)
tests each run 608 fallback scripts. Across 16 starting configurations,
they place successes, partial responses, authentication failures and
refusals at each applicable position. They also cover an empty primary
answer followed by a second chance. The 2,664 initial exchanges are
followed by 1,216 requests testing changed screen terms and an edited
Dictionary. The suites check the ordered configurations, audio, tokens,
result and suppression behavior. A successful response without vocabulary
can suppress the rejected Dictionary snapshot even if the answer is
empty. The tests distinguish transport success from usable words.

In a disposable copy, both services saved a changed suppression key after
a successful retry without vocabulary. The next-dictation checks caught
the unwanted terms. An aggregate comparison found 198 affected scripts
in each implementation. The 180-attempt scenario also detected the change.

The fixture uses a real Swift Dictionary with saved and restored test
preferences. Windows uses a scripted Dictionary and encoder. Window terms
come from test input. This check assumes stable, distinct terms within
the vocabulary budget. It does not establish screen extraction, concurrent
edits, model fidelity, actual billing or timing over a network.

## Reproduction

Run `./scripts/verify.sh`, or use these focused commands from the root with
the .NET 10 SDK on the path. Use `./scripts/verify-dictation.sh` for the additional
Mac refusal matrix.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.hints.prove
export JOT_HINT_CASES="$(mktemp)"
python3 verification/hints/cases.py > "$JOT_HINT_CASES"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'HintVerificationTests|EncodingVerificationTests.testLanguageChange'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*HintVerificationTests' --minimum-expected-tests 6)
rm -f "$JOT_HINT_CASES"
```
