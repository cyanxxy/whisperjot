# Long recordings and retry durability

The original queues could report a successful retry, delete its audio
and then revert to an older transcript. Both now require a successful
file write before replacing existing words. The shortest reproducer needs one existing row,
one failed metadata replacement and one reindex. It does not depend on
speech recognition quality or a particular model.

## Reproduce the loss

1. Start with a complete transcript `old` and its recording still present.
   Select **Never keep audio** before retrying.
2. Return a complete transcript `new words` from the retry. Refuse only
   the replacement of the row's `meta.json`. Leave SQLite and audio deletion
   working.
3. Both queues report recovery. The index shows `new words`. The retention
   check sees a complete result in memory and a complete result on disk.
   It removes the audio even though the results differ.
4. Allow writes again and reindex. History now reads `old` and there is no
   recording left to retry.

These steps describe the original behavior. The [Swift queue](../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift)
and [Windows queue](../../windows/src/WhisperJot.Core/History/RetryQueue.cs)
now preserve the original words and audio when the replacement fails.

### Original native fault matrix

Each core runs 12 cases with working storage and the same 12 with replacement
refused. Start with no transcript, an older partial or an older complete
transcript. Retry with a longer partial or a complete result. Set retention
to Never or Forever. The fixtures use temporary stores, block the Mac file
with the immutable flag or occupy the Windows temporary file path with a
directory, and lift the fault before reindexing.

| Prior transcript | Accepted retries per core | Lost on Mac after refused write | Lost on Windows Core after refused write |
| --- | ---: | ---: | ---: |
| None | 4 | 4 | 0 |
| Partial | 4 | 4 | 4 |
| Complete | 2 | 2 | 2 |

With working storage every accepted result survived reindexing. Both
implementations rejected the two partial retries of a complete transcript.
With the fault, Windows repaired metadata from the index only if the
metadata had no words. In one case per core the loss included the audio,
as described above. These counts describe the fixture, not real-world rates.

## First transcripts on Windows

The [recovery and retry tests](../../windows/tests/WhisperJot.Core.Tests/History/RetryQueueTests.cs)
block the metadata replacement for partial and complete first results.
History keeps the words in SQLite and retains the recording. Reopening
the store and draining again must not issue another upload. A subsequent
reindex repairs the file when access returns. Manual replacement of an
existing transcript still requires the file write.

## Symbolic checks

[prove.py](prove.py) translates the [Swift](../../macos/JotCore/Sources/TranscriptionClient/GGUF/LongClip.swift)
and [C#](../../windows/src/WhisperJot.Core/Transcription/Gguf/LongClip.cs)
rules by hand. For each of 22 obligations, Z3 must find consistent premises
and rule out the negated claim. An unknown result or timeout fails the check.

- **Cuts and coverage.** For any nonnegative sample count and positive
  integer window, a scan starts inside the search interval. Each step
  preserves candidate bounds and chooses the latest minimum among finite
  computed energies. Every cut advances the cursor by at most one window.
  The number of unprocessed samples strictly decreases. For any index, the
  emitted ranges cover it exactly once below the cursor and zero times
  elsewhere. The final tail extends this invariant to the full input.
- **Split budget.** At 320,000 samples or more, searching within 40,000
  samples of the midpoint gives two nonempty children. The left child's
  budget includes the right child and any later pieces. Neither child
  needs the 24,000-sample padding. With two split levels, the decoder sees
  at most three times the parent sample count, excluding initial padding
  and internal decoder work. Separate signed 32-bit bounds for scanner
  additions and pending counts assume at most 600 seconds at 16 kHz.
- **Joining and retrying.** A failed, partial or empty voiced piece sets a
  persistent gap flag. The text length includes separators between nonempty
  results. Split recovery can win a tie in UTF-16 length. Replacing existing
  text with a partial manual retry requires a strictly longer result and
  an already partial transcript. Length alone cannot establish meaning.
- **Reindexing.** Model a readable non-silent row, distinct nonempty old
  and new versions when present, successful indexing and deletion when
  requested, no competing edits and a refused write that leaves the old
  metadata intact. For any such lengths, an accepted result is lost on
  reindex exactly when the write failed and either the platform is macOS
  or there were previous words. Loss also removes the recording exactly
  when immediate removal is enabled, the write failed and both versions
  are complete. The solver produces a witness for each platform.

Four negative controls require counterexamples when a seam skips one sample,
a one-sample window can stall, an equal-length partial retry is accepted or
an empty voiced segment goes unmarked. The proofs concern the translated
rules. They do not prove machine-code equivalence, floating-point accuracy,
wall-clock deadlines, inference accuracy or durability across power loss.

## Checking the implementations

The [Swift](../../macos/JotCore/Tests/JotCoreTests/LongClipVerificationTests.swift)
and [C#](../../windows/tests/WhisperJot.Core.Tests/Transcription/LongClipVerificationTests.cs)
tests each check 12,384 pairs of lengths and windows, 35 equal-energy ties
and eight decisions about allowing splits. [cases.py](cases.py) generates
125 three-piece scripts and 100 two-child recovery scripts. The outcomes
are complete, partial, empty, failure and cancellation. The tests check
call order, sample boundaries, padding, cancellation and returned words.

A separate integration check sends 960,000 synthetic samples through a
temporary CAF or PCM file, local transcription service, retry queue,
retention and reindex. When the scripted decoder misses the middle piece,
History shows a partial result and retains the original file byte for byte.
A complete retry then replaces the words and removes the audio under Never.
These runs use no model download, hardware microphone or live service.
Windows Core runs under .NET on the Mac. Native Windows capture and the
native inference libraries remain outside this check.

Run `./scripts/verify.sh` from the root for all checks. To isolate this area
with uv and dotnet on PATH, run the following commands in order.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python verification/audio/prove.py
export JOT_CLIP_CASES="$(python3 verification/audio/cases.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'LongClipVerificationTests|PartialHistoryVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*LongClipVerificationTests' '*PartialHistoryVerificationTests' \
  --minimum-expected-tests 6)
```
