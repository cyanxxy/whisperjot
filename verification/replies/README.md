# Buffered transcription replies

The non-Gemini cloud engines can treat an incomplete response as an
answer. In the affected sessions, a fragment reached the insertion
adapter as a complete transcript, or a recording was discarded as
silence. Windows also retried two permanent Meta request errors until
the automatic retry budget ran out.

The test inputs are synthetic. They show how the clients respond to
specific replies and do not establish that a provider sends them in
ordinary use. No vendor was contacted and no API key was used.

## Missing Microsoft phrase text

The [Microsoft transcription reference](https://learn.microsoft.com/en-us/rest/api/speechtotext/transcriptions/transcribe?view=rest-speechtotext-2025-10-15)
describes the full transcript per channel in `combinedPhrases`, with
string-valued `text`. The clients treat an empty array as silence. The
verification requires every entry in a nonempty array to supply a string
before it counts as a complete answer.

The [Swift reader](../../macos/JotCore/Sources/TranscriptionClient/Engines/MicrosoftEngine.swift)
filters out entries without string text. The
[Windows reader](../../windows/src/WhisperJot.Core/Transcription/MicrosoftEngine.cs)
also skips them. Both reject a non-object array member. Neither marks
a filtered answer partial.

For example, the following HTTP 200 body led both apps to insert
`first last` and remove the master recording under Never keep audio.
The scripted service had a complete answer ready on a second attempt.
The clients never requested it.

```json
{"combinedPhrases":[{"text":"first"},{},{"text":"last"}]}
```

The parser matrix includes every array of length zero through three over
seven entries. Three objects have string text, three have missing, null
or numeric text, and one entry is null. Of 400 arrays, **219 malformed
arrays were accepted** per platform. Of those, 138 returned words and
81 returned empty or whitespace-only text.

Sixteen coordinator tests combine four malformed responses, a half-second
or one-second recording and either a complete or repeated malformed reply
on retry. The input is loud and the speech gate is disabled.

| First reply | Cases per platform | Observed outcome |
| --- | ---: | --- |
| Missing middle or last text among readable phrases | 8 | Inserted a fragment as complete and removed the audio |
| No readable text, 0.5 s | 4 | Classified silent, no History row, no audio |
| No readable text, 1 s, second reply malformed | 2 | Stored an empty-transcript failure instead of a retryable network error |
| No readable text, 1 s, second reply complete | 2 | Inserted the complete answer |

The half-second case also exercises the [existing second-chance cutoff](../speech/README.md).
The new finding is the conversion of a malformed response into an
apparently successful result before that cutoff is applied.

## Windows can accept just the first JSON value

A [JSON text](https://www.rfc-editor.org/rfc/rfc8259.html#section-2)
contains one value with optional surrounding whitespace. These batch
clients expect one buffered document. The
[Windows helper](../../windows/src/WhisperJot.Core/Transcription/EngineWire.cs)
reads a value with [JsonDocument.TryParseValue](https://learn.microsoft.com/en-us/dotnet/api/system.text.json.jsondocument.tryparsevalue?view=net-10.0)
and returns it without checking whether the body has more content.

The cases append an object, Boolean, ordinary text, a second transcript,
an incomplete object or an array to a valid answer. All 36 passed the
Windows prefix reader. The [Swift reader](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
and the separate Swift Microsoft reader rejected them all. Both
platforms accepted ordinary trailing whitespace.

For each service, two session scripts return two documents in one body.
The first contains `first`, the second `second`. The next request, if
made, returns either a complete replacement or the same malformed body.
Windows inserted `first` in all 12 cases, never retried and removed the
audio. Mac recovered the six complete replacements and kept a retryable
recording after the six repeated failures.

## Windows Meta request failures spend the network retry budget

[HTTP 415](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.16)
and [HTTP 422](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.21)
indicate problems with the request content. The
[Swift Meta mapper](../../macos/JotCore/Sources/TranscriptionClient/Meta/MetaClient.swift)
uses the common bad-request rule. The
[Windows Meta mapper](../../windows/src/WhisperJot.Core/Transcription/MetaEngine.cs)
falls through to the network category. This is a client policy comparison.
The test makes no assumption about the likelihood of either status from Meta.

With no vocabulary or language hints, each refusal on Windows caused two
initial sends. Five reconnect attempts each sent the same recording twice
more. Two further reconnects did nothing. History then said
`retry_exhausted`, with audio preserved. The other five Windows providers
and all six Mac providers stopped after one request and kept the audio
with `bad_request`. Vocabulary-specific retries are covered separately in
[language hints](../hints/README.md).

## Evidence and bounds

[cases.py](cases.py) generates the same fixtures for both clients.
Providers are OpenAI, OpenRouter, ElevenLabs, xAI, Meta and Microsoft.
The first four use `text`, Meta uses `transcript`, and Microsoft uses
the phrase array. The expected shapes come from the client contracts
and [shared response fixtures](../../shared/vectors).

| Direct parser or mapping checks per client | Count |
| --- | ---: |
| Nine valid strings with and without trailing whitespace | 108 |
| All proper prefixes of six representative responses | 124 |
| Incorrect top-level types and absent or invalid fields | 66 |
| Extra content after the first value | 36 |
| Microsoft arrays | 400 |
| HTTP 400 through 599, each with two bodies per service | 2,400 |

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/VendorReplyVerificationTests.swift)
and [Windows tests](../../windows/tests/WhisperJot.Core.Tests/Transcription/VendorReplyVerificationTests.cs)
also run 88 sessions each. They check request counts, coordinator outcomes,
inserted words, History after reindexing and the master file under Never
keep audio. Each platform passed the 48 ordinary controls. These cover
success, a valid empty result followed by text, a recovered 503, two
missing-field replies, and HTTP 400, 401, 404 and 429. No actual keystrokes
are sent. The Windows suite uses real engines and encoders with the test
HTTP handler. XCTest uses a test engine with a WAV body, a local URLProtocol
and the actual HTTP handling, provider decoders, service and coordinator.

[mac.py](mac.py) additionally compiles the provider request methods
against the current Swift package. [Requests.swift](Requests.swift)
replaces the HTTP post with a recording adapter and submits each scripted
reply independently, even replies that a short-circuited session never
consumes. All 134 multipart forms had the expected field, filename,
media type and WAV or FLAC marker for the default models. The same
malformed Microsoft inputs produced 24 response mismatches.

[check.py](check.py) independently parses all 734 HTTP 200 cases and
checks the 88 session expectations. It enumerates 1,458 sequences of
three answers and two duration classes. Accepting malformed phrases,
ignoring trailing data and retrying a format refusal each change the
result or the number of sends. [Z3](prove.py) checks 14 properties of
phrase accounting, message consumption, retry decisions and budgets.
Five negative controls require concrete witnesses. The three-call
bound applies to engine invocations with no keywords, language fallback,
rate-limit waits or additional service-specific retries. The twelve-send
bound assumes one stable retry row, continuing network failures and
a single five-attempt budget.

In disposable sources, substituting words for valid empty strings broke
ten Swift parser cases. Returning an empty string on a missing Windows
field broke 55 shape checks, 86 truncated replies and five session
controls. The checks do not prove wire delivery, cancellation at every
transport boundary, model accuracy, arbitrary JSON parsing or the
behavior of streaming services.

## Reproduction

Run `./scripts/verify.sh`, or run the following from the root with the
project toolchains. The reference checks pass. The native tests and
request probe return failure for the examples above.

```bash
export JOT_VENDOR_CASES="$(mktemp -d)"
python3 verification/replies/cases.py "$JOT_VENDOR_CASES"
python3 -m verification.replies.check
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.replies.prove
swift build --build-tests --package-path macos/JotCore
python3 -m verification.replies.mac
JOT_VERIFY=1 ./macos/scripts/test.sh --filter VendorReplyVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*VendorReplyVerificationTests' --minimum-expected-tests 10)
```
