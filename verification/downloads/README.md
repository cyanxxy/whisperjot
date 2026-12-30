# Model downloads, retries and progress ownership

The [Mac installer](../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFDownloader.swift)
now requires an HTTP 200 body to match the pinned size before replacing
any saved bytes. Empty and short bodies use the three-attempt budget and
return to the origin URL. Valid nonempty 206 ranges still advance the
offset and reset the budget. The [Mac tracker](../../macos/JotCore/Sources/Support/ModelDownloads.swift)
accepts progress only from the active attempt for that category.

The Windows installer still has both cycles described below. The tables
and traces in the next two sections record the original findings before
the Mac fixes.

The tests use 4,096-byte fixtures in temporary directories, injected
transports, and no real models or network requests. They exercise the
production download loops, file writes, validation and final installation.
The scripted responses include malformed bodies and server errors. The
results say nothing about the frequency of these responses at a vendor.

## Original failure with repeated successful responses

1. Start with the first 1,024 bytes of the synthetic file in a partial.
2. Ask for the remainder. The simulated server ignores the range and
   answers HTTP 200 with only the first 1,024 bytes.
3. Both installers replace the partial with those bytes and reset the
   failure counter. The next request begins at the same offset.
4. Repeat the response. The file, request offset, next URL and remaining
   retry budget return to the same state.

Ignoring a range and sending a complete representation is supported by
[HTTP range semantics](https://www.rfc-editor.org/rfc/rfc9110.html#section-14.2).
The problematic response is incomplete relative to the selected model.
The [Mac installer](../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFDownloader.swift)
and [Windows installer](../../windows/src/WhisperJot.Core/Transcription/Gguf/GgufDownloader.cs)
both allow a shorter 200 response to restart the transfer. Neither checks
whether that restart made progress towards the pinned size.

| Server pattern | Mac requests | Windows requests |
| --- | ---: | ---: |
| Always return the same first 1,024 bytes with status 200 | 9 | 9 |
| Always return zero bytes with status 200 | 9 | 3 |
| Alternate an empty 200 with a valid first 1,024-byte range | 9 | 9 |

The nine-request cases used six scripted replies followed by three
forced 503 errors to stop the experiment. No incomplete file was installed.
The state graph establishes repeatability beyond the finite replay.
Windows rejects an empty body, but it has already truncated the partial.
The next successful range can restore the same prefix and reset the
failure counter. Mac also accepts an empty 200 as a successful restart.

## Original failure with delayed Mac progress

Start a download, retain its progress callback and let it finish. Start
a new download in the same category and report 25%. Deliver an old
87.5% update. The [Mac tracker](../../macos/JotCore/Sources/Support/ModelDownloads.swift)
checks whether the category is running. It accepts the old value.
[Settings](../../macos/App/Sources/Windows/SettingsWindow.swift) reads the
fraction by category, so it can show progress for the wrong transfer.

All five categories reproduced the issue after both completion and failure
of the first attempt. The [Windows tracker](../../windows/src/WhisperJot.Core/Transcription/Gguf/ModelDownloads.cs)
checks the running object as well as the model ID. Both Windows controls
kept the new fraction and raised no extra change event. Neither result
implies that stale progress changes the bytes installed.

## What the checks establish

[check.py](check.py) explores two download items and up to two attempts
per item. Progress labels identify the reporting attempt. Reports can
arrive after completion or after a new start. Mac also allows clearing
a stored failure. The Mac graph has 81 states and 486 edges. Windows
has 81 states and 450 edges. Controls deliberately allow duplicate starts,
leave progress visible when idle or drop either ownership check.

A separate four-unit transfer model tracks file length, consecutive
failures and the origin or redirected URL. It has no cycle with strictly
advancing 206 replies, complete 200 replies and failures that preserve
the partial. With short and empty 200 replies included,
the Mac graph has 17 states and 60 edges with no cycle. Windows still
has a repeated state for each of the two problematic patterns.

[prove.py](prove.py) checks 16 symbolic obligations. Under the advancing
contract, the positive integer

```text
3 × (total bytes − saved bytes) − consecutive failures
```

decreases with every response. One advancing byte pays for resetting up
to two failures. This bounds requests by three times the number of bytes
remaining at the start. The stronger bound one might expect from an
8 MiB request size requires the server to actually send that much.
The proof also checks the inclusive requested end, contiguous append
offsets and failure behavior under an abstract atomic replacement.
Four controls require counterexamples for off-by-one ranges, repeated
bytes and two cases of lost progress.

The arithmetic uses mathematical integers. The separate signed 64-bit
request bound assumes at most 2⁶³ − 8 MiB total bytes. The append proof
assumes a single writer, valid range contents and complete writes. The
publication model assumes successful validation and atomic replacement
are required. The tests do not establish atomicity during power loss,
model authenticity, OS cache behavior or the correctness of inference.

## Implementation replays

[cases.py](cases.py) generates three consecutive responses from six
choices, followed by either a final range or a full 200 response. The
choices are an advancing piece, wrong offset, missing offset, empty 206,
oversized body and HTTP 503. Each script starts from zero or half the file.
The [Swift](../../macos/JotCore/Tests/JotCoreTests/DownloadVerificationTests.swift)
and [C#](../../windows/tests/WhisperJot.Core.Tests/Transcription/DownloadVerificationTests.cs)
tests each replay 864 scripts. They stop consuming the script at success
or exhaustion. They check every requested range, the switch back to origin
after failure, reported fractions, saved bytes and final destination.

The regular Swift suite also checks short 200 bodies from zero, equal
and longer saved prefixes, empty bodies, and an empty response alternating
with a replay of the first range. All five scripts must stop after three
requests and preserve the partial and previous destination. A separate
script alternates empty responses with ranges that start at the requested
offset. Those ranges must finish the download. The delayed progress test
runs after success and failure for every category in the regular suite.

The Windows fixture sets the piece timeout to infinite. Its RetryClock
advances each one-shot retry as soon as the downloader registers it.
This keeps a slow file write from using up a fixed number of scheduler
yields before a retry has been scheduled. The fixture checks the delay
requested and the order of the transfers. It does not measure elapsed time
or model cancellation during a retry pause.

For each platform 364 cases installed the expected file and 500 exhausted
the attempt budget while preserving the previous destination and the
expected partial. Four cancellation cases per core interrupted a request
after zero through three complete pieces. Each resumed from the right
offset, installed the original bytes and avoided a new fetch on a repeated
install. Mac uses an injected cancellation error. Windows cancels the
request token. The transfer fixtures do not cover cancellation partway
through an OS write or after the last byte but before promotion.

## Reproduction

Run `./scripts/verify.sh`, or run each of these commands from the root.
The combined model still exits with failures for the Windows cycles.
The Mac checks and arithmetic checks should pass.

```bash
export JOT_DOWNLOAD_CASES="$(mktemp)"
python3 verification/downloads/cases.py > "$JOT_DOWNLOAD_CASES"
python3 verification/downloads/check.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.downloads.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'DownloadVerificationTests|DownloadOwnershipVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*DownloadVerificationTests' --minimum-expected-tests 4)
rm -f "$JOT_DOWNLOAD_CASES"
```
