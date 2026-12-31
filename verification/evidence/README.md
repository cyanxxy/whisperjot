# Learning evidence over time

A spelling change normally needs two sightings. A declined word should
stay skipped until the user allows it again or clears learning history.
The checks below separate pending evidence, skipped words and the
Dictionary itself. They use temporary stores, injected dates and
synthetic text.

## Refusals survive later removals

Undo a History correction from `Mansur` to `Mansour`, remove 200 other
distinct learned terms and reopen the evidence store. Both apps must
still skip `Mansour`, including in History Fix. Previously the 201st
refusal evicted the oldest and let the name return without Allow.

The [Swift store](../../macos/JotCore/Sources/Learning/LearningStore.swift)
and [C# store](../../windows/src/WhisperJot.Core/Learning/LearningStore.cs)
retain every distinct case-folded refusal in recency order. Repeating
a refusal moves it to the end. Allow removes only that word. Allow All
clears refusals and keeps pending sightings. Reset clears both. This
matches the [published Undo behavior](../../docs/PRIVACY.md). The
200-entry limit and 30-day expiry apply only to pending sightings.
Previously evicted refusals cannot be recovered from the saved list.

## One observation gives each evidence key one sighting

Change both names in `ask Mansur about mansur today` to `Mansour`.
One spelling sighting remains pending until a second observation.
Previously the diff kept both original casings and credited them to
the same counter.

[Swift](../../macos/JotCore/Sources/Learning/EditLearner.swift) and
[C#](../../windows/src/WhisperJot.Core/Learning/EditLearner.cs) keep
the first occurrence of each key in the diff and in directly supplied
batches, including History Fix. The key combines the correction kind,
lowercased original and case-sensitive replacement.

The [Mac test](../../macos/JotCore/Tests/JotCoreTests/EvidenceVerificationTests.swift)
uses the production watcher and a scripted field reader, with the
next-dictation check triggering the read. The [Windows test](../../windows/tests/WhisperJot.Core.Tests/Learning/EvidenceVerificationTests.cs)
replays the same four inputs through the diff and accumulator only.
It does not establish that Windows currently runs a field watcher.
The separate explicit History-fix policy may accept a name immediately.

The [Mac watcher replay](../../macos/JotCore/Tests/JotCoreTests/LearningVerificationTests.swift)
also holds the timed read open while a follow-up is requested. It tries
all 32 combinations of two original casing orders and four edit masks
per read. The first corrected occurrence can change between reads.
The pending count and notices must agree with the union of evidence keys,
including on the next insertion. A separate sequential replay turns
learned casing off before the second read and checks it stays off.

## Windows can forget a removal on reopen

Let the Dictionary write succeed but block the sibling temporary file
for the learning evidence update. The [learning coordinator](../../windows/src/WhisperJot.Core/Learning/EditLearningCoordinator.cs)
returns success from Forget. The word is removed and the current process
lists it as skipped. Restore write access and reopen both stores without
another change. The word is gone from the Dictionary, but the refusal is
gone too. Repeating the History correction adds it back. The same test
with a writable evidence file keeps it skipped.

## Windows can confirm Delete All while earlier evidence survives

The [portable UI probe](../history/windows.py) compiles the confirmation
and feedback branch of [PrivacyPage](../../windows/src/WhisperJot.App/Pages/PrivacyPage.xaml.cs)
and [WhisperJotServices.DeleteAllHistory](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs).
[The fixture](Privacy.cs) substitutes an idle coordinator, a confirmation
response and a message recorder. The History, Dictionary and learning
stores use their production file operations.

For each schedule, seed neither kind of evidence, a pending spelling
only, a declined word only, or both. Seed one unrelated Dictionary entry
and one History row. Every confirmed deletion removed that row and kept
the Dictionary entry. In nine of the 28 cases the page said “History
deleted.” but earlier evidence returned on reopen.

| Schedule | Cases with a misleading success message |
| --- | ---: |
| Cancel the confirmation | 0 of 4 |
| Ordinary deletion | 0 of 4 |
| Initial read unavailable, restored before deletion | 0 of 4 |
| Read unavailable through deletion | 3 of 4 |
| Same read failure, then a later unrelated change | 3 of 4 |
| Reset write refused, then close | 3 of 4 |
| Same write failure, then a later successful change | 0 of 4 |

In six of those nine cases, one later correction from `kubernetis` to
`kubernetes` crossed the two-sighting threshold. An earlier sighting
from the deleted History still counted.

When the initial document cannot be read, Reset sees an empty stand-in.
It returns that object unchanged, so [JsonDocumentFile](../../windows/src/WhisperJot.Core/Settings/JsonDocumentFile.cs)
queues no reset for replay. If only the write failed, memory does contain
the reset and a later successful change saves it. The page bases its
success message on the number of recording folders left behind. The
learning reset reports no separate persistence result.

## Evidence and bounds

[The batch generator](cases.py) covers four initial sizes from 197 to
200, five age layouts and eight batches of one to three inputs. All
160 cases match in both cores. They cover tied sightings, oldest-first
and newest-first lists, and ages spanning the cutoff. The reference
first removes expired entries, resolves repeats, then retains at most
200 pending spelling pairs. A reappearing expired key gets a new
timestamp. Equal timestamps preserve input order under the
[Swift sort](https://developer.apple.com/documentation/swift/array/sort%28by%3A%29)
and [.NET OrderBy](https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.orderby?view=net-10.0)
contracts reviewed on 2026-12-26.

Fifteen persisted cases per core combine five ages with an unchanged
pair, changed wrong-form casing or changed right-form casing. The old
sighting counts at exactly 30 days and expires one millisecond later.
A changed right form has its own counter. Additional controls cover
refreshing an existing refusal at four positions, allowing one word,
allowing all words without clearing pending evidence, and resetting
the evidence store.

[Seventeen Z3 checks](prove.py) cover expiry, the number of pending and
discarded keys, stable rank, refusal retention, folded duplicate credit
across a batch and both reads, and successful resets. Seven controls
require counterexamples for an early cutoff, premature eviction, a
permanent-refusal claim under a bounded list, mixed-case credit in a
batch or between reads, a lost deferred reset and a refused write before
shutdown. The arithmetic assumes monotone time and mathematical integer
counts. The batch proof assumes distinct incoming evidence keys. The
casing test separately checks that assumption.

The Mac test reopens named preference suites in one process. It saves
and restores the test host's Dictionary. Windows uses new store instances
under temporary roots on macOS. Real UI timing, clock rollback, concurrent
processes, failures inside a filesystem write and power loss remain open.

In a disposable copy, both cores expired sightings at exactly 30 days
and limited pending corrections to 199. The age and capacity tests
detected both deliberate changes. The existing learning vectors also
detected the age change.

## Reproduction

Run `./scripts/verify.sh`, or run each of these commands from the root with
the .NET 10 SDK on the path. The Windows write-failure and UI probes still
exercise the persistence issues above. The Windows UI probe also runs the History and
Dictionary file checks.

```bash
export JOT_EVIDENCE_CASES="$(mktemp)"
python3 verification/evidence/cases.py > "$JOT_EVIDENCE_CASES"
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.evidence.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter EvidenceVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*EvidenceVerificationTests' --minimum-expected-tests 8)
python3 verification/history/windows.py
rm -f "$JOT_EVIDENCE_CASES"
```
