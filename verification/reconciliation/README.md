# Recovery, retention and queued recordings

The original failures below occurred when the app salvaged a recording
under a second ID. Both implementations now reuse the indexed ID and
preserve existing words while making the salvaged row manual-only.

The [Mac 0.4 tests](../../macos/JotCore/Tests/JotCoreTests/HistoryProtectionVerificationTests.swift)
also take the next step. A user requests an on-device Retry of a
salvaged recording and it fails. In 0.3.5 all four subsequent automatic
triggers could dispatch it after a switch to the cloud. The new check
reopens the store, runs recovery and all four triggers, and counts only
the user’s request. A second explicit attempt succeeds. Another 45 cases
cross five manual-only decisions with nine failure classes and check
the saved metadata, retained recording and absence of queue notices.

The tests use temporary SQLite databases, real session directories,
synthetic audio and local transcription doubles. The Mac fixture uses
a 12-second CAF and Windows uses 16-bit mono PCM. A request here means
that the queue passed audio to a scripted transcription service. Nothing
was sent over the network.

## Automatic retry after metadata loss

The [privacy contract](../../docs/PRIVACY.md) assigns automatic retries
to the original service. Older recordings without a saved service may use
the current selection. The [Mac metadata](../../macos/JotCore/Sources/HistoryStore/SessionMeta.swift)
and [Windows metadata](../../windows/src/WhisperJot.Core/History/SessionMeta.cs)
code also specify that a recording recovered from audio alone requires
manual Retry. The original metadata in these tests includes a provider.

1. Leave a failed local-model recording in History and select Gemini.
   With the original metadata in place, the automatic queue skips it.
2. Remove the synthetic `meta.json` or replace it with an incomplete
   document. Keep both the audio and SQLite index.
3. Run launch recovery. It rebuilds metadata from the audio, assigns a
   new ID and marks the result failed with `meta_unreadable`. There is
   no provider in this replacement. The scanner makes no request.
4. Trigger the automatic queue. The original indexed row still offers
   a retry for the old failure. The queue opens the folder, reads the
   replacement metadata and treats its absent provider as an older
   recording. The Gemini test double receives the recording without
   anyone selecting Retry.

The [Swift queue](../../macos/JotCore/Sources/HistoryStore/RetryQueue.swift)
and [Windows queue](../../windows/src/WhisperJot.Core/History/RetryQueue.cs)
query eligible rows once per drain, then read the current metadata from
each folder. They check for certain completed states. They do not require
the current ID and retry eligibility to match the queued item.

Each platform runs ten original row shapes, three metadata conditions
(intact, missing, malformed), two initial index states and four triggers.
The current service is Gemini. The original service is Parakeet for
`local_model` and OpenAI otherwise. With intact metadata or an empty
initial index, no unexpected request occurred.

| Original indexed row | Triggers selecting the stale row | Unexpected calls per platform |
| --- | --- | ---: |
| Queued for network | All four | 8 |
| Failed local model | All four | 8 |
| Timeout | All four | 8 |
| Authentication failure | Launch or key change | 4 |
| Model failure | Key or configuration change | 4 |
| Older interruption, permanent failure, inserted, partial recovery or long cancellation | None | 0 |

Both implementations produced **32 automatic calls in 240 cases**.
Eight involved the original on-device selection. A second drain after
a successful answer made no additional call. In a separate positive
control, all 16 eligible intact cases reached their original service.
All 80 explicit retries of recovered recordings reached the selected
service exactly once, with the manual request flag set. This also
checks that the subsequent automatic drain respects the successful result.

### A candidate selected before recovery

A second test queues two rows and pauses the first request while the
index is rebuilt. The second row belonged to an on-device model.
In a comparison schedule the test removes just that row from SQLite
before the rebuild, leaving its recording intact. This simulates
eliminating the old index entry while the earlier query still holds a
copy. The two intact controls skip the second request. The four missing
or malformed cases still select it, with or without the original row
left in SQLite. This schedule checks a queue already in progress. The
ordinary launch reproduction above needs no overlap.

## Two History rows for one folder

Both the [Mac History store](../../macos/JotCore/Sources/HistoryStore/HistoryStore.swift)
and the [Windows History store](../../windows/src/WhisperJot.Core/History/HistoryStore.cs)
use the session ID as the primary key.
The ID recovered from the folder name is stable on later scans, but
differs from the original session ID. Upserting it keeps the original
row. The final pruning pass retains both because their folder still
exists.

The test rebuilds twice and compares the sets of visible IDs. All 60
cases per platform were stable on the second pass. Twenty cases still
had two rows each. All were previously indexed with missing or malformed
metadata. Deleting the recovered row removed the shared folder and
left the other row visible in all 20. Another reindex pruned the leftover.
This explains how a test of repeated scans alone can pass while the
one-recording, one-row rule fails.

## The same recording can spend the retry budget twice

The timeout replay keeps the original provider selected. Each step
reindexes and then signals network restoration once. The endpoint
always times out. The test compares the service call count with the
attempt count saved in the current metadata.

| Starting condition | Calls on seven successive reconnects |
| --- | --- |
| Original metadata, with or without an existing index | 1, 1, 1, 1, 1, 0, 0 |
| Missing or malformed metadata with an empty index | 0, 0, 0, 0, 0, 0, 0 |
| Missing or malformed metadata with the original queued row indexed | 1, 2, 2, 1, 1, 1, 1 |

The first timeout makes the replacement row eligible. Each of the next
two drains sees two IDs and spends two attempts on one folder. The
fifth failure marks the replacement exhausted. The stale queued row
remains eligible and continues to select it. This is nine calls within
the test window. The separate 24-hour time limit still applies.

## Intact recordings and retention

[cases.py](cases.py) generates an independent reference for a manual
retry start S, its reply R, a retention sweep W and an index rebuild I.
All 12 orders with S before R run against a two-day-old recording, with
no earlier text, a partial transcript or a complete one. The reply is
complete, a longer partial, or a timeout. The policy is never keep,
forever, or one day. The simulated service already has the audio when
an operation falls between S and R.

All 324 cases passed on each platform. The queue sent 288 requests and
found audio already gone in 36 cases. The results included 96 complete
recoveries, 68 partial recoveries, 88 preserved texts and 36 failures
without previous text. After one more reindex, the raw and displayed
text, partial status, file presence and outcome matched the reference.
The one-day setting expires even a partial result. Never keep spares it.

## Formal evidence and limits

[check.py](check.py) explores a reference model with eight states and
18 edges. Its original failure control explores 180 states and 381 edges for one recording
and two possible IDs, including both query orders on tied timestamps,
a pending queue snapshot, reindexing, deletion, success and timeouts.
Counts above five share one state once failure is marked exhausted.
The comparison model requires a unique folder association and checks
the current ID and eligibility at use. Together these rules remove all
five invariant violations. Enforcing only unique membership leaves the
already-selected case. Rechecking the candidate alone leaves duplicate
and leftover rows. The model assumes those guards. Separate native tests
check the saved ID, words, dispatch and deletion against production code.

[prove.py](prove.py) checks 18 symbolic obligations and six negative
controls. An array indexed by arbitrary integer IDs represents the
folder map. The replacement proof assumes the incoming ID is free or
already belongs to that folder. The retry arithmetic assumes a fixed
provider, continuing timeouts and drains within the retry window.
The retention proof assumes successful persistence and individual
operations as ordered by the schedule. It does not cover arbitrary
file corruption, permissions, a competing database process, partial
reads during encoding, native UI refresh or actual provider delivery.

The [Swift](../../macos/JotCore/Tests/JotCoreTests/ReconciliationVerificationTests.swift)
and [C#](../../windows/tests/WhisperJot.Core.Tests/History/ReconciliationVerificationTests.cs)
tests execute both queues, launch recovery, retention and SQLite code.
In disposable copies, allowing Never to purge partial answers broke
the schedule checks. Swift recorded 40 mismatches. Windows observed
276 calls instead of 288. Removing the manual request flag broke the
explicit-retry controls on both platforms.

## Reproduction

Run `./scripts/verify.sh`, or run the commands below from the root with
the project toolchains. Run both native suites to check implementation behavior.

```bash
python3 verification/reconciliation/check.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.reconciliation.prove
export JOT_REINDEX_CASES="$(python3 verification/reconciliation/cases.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter ReconciliationVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*ReconciliationVerificationTests' --minimum-expected-tests 6)
```
