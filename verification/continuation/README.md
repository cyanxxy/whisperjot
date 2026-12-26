# Gemini batch continuations

A dictation can take several replies. Keep the words already received if
a later request fails, tell the user when the answer is partial, and stop
when the time or round budget runs out. Cancellation by the caller must
propagate when the transport reports it.

## Windows can resend after the deadline

1. Give [TranscribeInteractionAsync](../../windows/src/WhisperJot.Core/Transcription/GeminiClient.cs)
   the 32-second budget for an eight-second recording. The first reply
   supplies `first` and a continuation token at 29 seconds.
2. The second request receives HTTP 429 immediately with a four-second
   retry delay. Three seconds remain in the original budget.
3. `PostAsync` accepts waits up to eight seconds and gives each attempt
   the same timeout. The fake clock reaches 33 seconds, a third upload
   starts and the client accepts `first last` as complete.

The shared deadline property requires stopping after the second request
with `first` marked partial. Windows documents the timeout on its inner
HTTP helper as per attempt. That local rule conflicts with the remaining
time computed in the outer loop. The Mac
[inline wait decision](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
rejects this wait. This check covers the interaction client, before any
additional retry by the service or History.

## Windows can add a space inside an accented word

Send `caf` followed by the last letter of `café`. With U+00E9 the result
is `café`. With the equivalent U+0065 U+0301 the Windows client produces
`caf é`, even after normalization. The Windows join checks the first
UTF-16 code unit. The [Swift join](../../macos/JotCore/Sources/TranscriptionClient/GeminiClient.swift)
checks a whole character and returns `café` in both cases. This demonstrates
a difference in the two implementations with synthetic text. How often a
provider splits a word this way is unknown.

## Evidence and bounds

[Google's Interactions reference](https://aistudio.google.com/api-reference/interactions-api)
describes returning the latest opaque token unchanged. Reviewed on
2026-12-26. The tests assume each reply contributes new text and the
request repeats the audio. The reference does not establish those two
assumptions for this use. A repeated word can be intentional. The checks
preserve repeated text and make no claim about how to interpret overlapping
or cumulative replies from a live service.

[prove.py](prove.py) uses Z3 to check 14 obligations. It models the
decision after parsing one reply at each possible round, with arbitrary
nonnegative fragment sizes and exact real time. The remaining round count
decreases on continuation. The two-second guard stops new rounds, only a
completed reply gives a complete answer, and failures retain a partial
answer when the client has words. Output offsets partition into the old
prefix and the new fragment, excluding any added separator. Two checks
bound a retry under a shared deadline. Four negative controls require
witnesses for overwriting a prefix, a sixth round, a wait beyond the
budget and reuse of a timeout after waiting.

[The generator](cases.py) enumerates 2,179 conversations, comprising
9,967 HTTP exchanges per client. Every prefix of zero to four rounds
over three resumable replies ends in one of 16 terminal replies. All
243 five-round resumable prefixes test exhaustion. The outcomes are
484 complete, 1,644 partial and 51 errors. The checks compare the full
request JSON, number of requests, answer and partial flag or thrown
transcription error. They include repeated and changing tokens, leading
and trailing spaces in tokens, empty fragments, multiple output steps,
unrelated content, missing tokens, malformed JSON and HTTP failures.
Error subclasses are outside this comparison.

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/ContinuationVerificationTests.swift)
inject a thrown cancellation in each of the five positions. The
[Windows tests](../../windows/tests/WhisperJot.Core.Tests/Transcription/ContinuationVerificationTests.cs)
cancel a pending HTTP handler in each position. Both check the exact
two-second boundary. Swift also checks 70 combinations of elapsed time
and retry delay. The scripted clients exercise real request serialization
and parsing. The clocks and transports are substitutes. Separate
[deadline checks](../timing/README.md) cover clock changes, late wakes,
buffered replies after cancellation and the same Windows timer reset
across 18 interactions. OS scheduling, actual delivery and recognition
accuracy remain open.

In a disposable copy, both clients trimmed whitespace from continuation
tokens and permitted a new round with exactly two seconds left. Each
native suite caught both changes. Removing the mutations left the two
Windows discrepancies above.

## Reproduction

Run `./scripts/verify.sh`, or use these focused commands from the root with
the .NET 10 SDK on the path. The Windows suite currently reports the two
failures above.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.continuation.prove
(
  set -eu
  JOT_INTERACTION_CASES="$(mktemp)"
  trap 'rm -f "$JOT_INTERACTION_CASES"' EXIT
  export JOT_INTERACTION_CASES
  python3 verification/continuation/cases.py > "$JOT_INTERACTION_CASES"
  JOT_VERIFY=1 ./macos/scripts/test.sh --filter ContinuationVerificationTests
  cd windows
  dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
    --filter-class '*ContinuationVerificationTests' --minimum-expected-tests 5
)
```
