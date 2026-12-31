# Mac reliability proofs

Run [verify-dictation.sh](../../scripts/verify-dictation.sh) from the root
with the [Mac toolchain](../../AGENTS.md), Python 3.9+ and
[Lean 4.37.1](../hud/README.md#running-lean). Run one Swift test host at
a time. The command uses temporary recordings, scripted responses and
offscreen controls. No API key, microphone or .NET SDK is needed.

[check_lean.py](check_lean.py) compiles fresh modules, checks 130 named
theorems for unexpected axioms and reduces 3,297 distinct concrete
equalities in the kernel. These extend the theorems across
[session](../session/README.md), [pill](../hud/README.md) and
[dictation](../dictation/README.md). The numbers count declarations and
examples. They do not measure the percentage of Swift code proved correct.

## What is proved

| Model | Theorems | Scope |
| --- | ---: | --- |
| [Recovery](Recovery.lean) | 14 | An ordered scan sends at most one recording. Live and revoked rows do not consume the slot. The first eligible interruption consumes it even when its transcript is stored or the provider differs. Missing provider IDs use the legacy rule. |
| [Drain](Drain.lean) | 20 | Trigger priority, duplicate elimination, account and configuration walls, selected service, identity, quota day and reconnect eligibility. A stalled model repair stays with the same provider until a full pass. A budget accepts at most five charged failures. The 24-hour limit excludes equality. |
| [Retention](Retention.lean) | 15 | Immediate removal requires matching row identity and raw and cleaned words on disk. A partial on either side prevents immediate purge. The cleanup decision protects active encodes and unrelated files, and counts only successful removals. |
| [Revision](Revision.lean) | 13 | A returned partial may replace stored words only when the old result was partial and shorter in UTF-16. Older cleaned-only transcripts survive partial replies. Any nonempty sequence of saved edits supersedes an earlier manual retry, even after reverting the wording. Deleted rows stay deleted. |
| [Stream](Stream.lean) | 12 | The ring keeps the longest recent suffix that fits. Every appended byte is accounted for across eviction, draining, successful sends and failure. Matching the entire disk length implies the same ordered packets, including when a new batch arrives during a send. |
| [Insertion](Insertion.lean) | 12 | Secure input, clipboard use, destination receipts and Return eligibility. A Return needs direct insertion or an observed paste read, the original app, no known field change, an enabled setting and no final secure input. The batch proof also requires accepted complete words from the current session. |
| [Learning](Learning.lean) | 16 | Two spelling keys share a refusal. The exact 30-day boundary still counts. An explicit fix can clear one key without losing the other. Undo checks the notice snapshot, removes only automatic entries and preserves later user changes. |
| [Notices](Notices.lean) | 7 | Repeated entry IDs preserve first position and receive the latest payload. Merging preserves uniqueness, headline and the fields to undo. Creation takes precedence over later field changes. |
| [Correction](Correction.lean) | 13 | A rejected correction leaves the editor and draft intact. The saved version must match the one displayed or explicitly confirmed. A second replacement invalidates confirmation. Keeping the original words over a changed answer writes them back without teaching the Dictionary. |
| [Retry feedback](RetryUI.lean) | 8 | The success cue requires a complete saved result. A partial gets a warning. Neither a one-time request nor an unsuccessful provider switch can grant a new background permission. |

## Comparing Lean and Swift

[The fixture generator](cases.py) writes new cases to a temporary JSON
file only after Lean checks their expectations. The [native replay](../../macos/JotCore/Tests/JotCoreTests/ReliabilityProofVerificationTests.swift)
covers the following combinations.

- **121 recovery scans** cross eleven first and second rows with an eligible
  third row. Each scan runs twice. The cases include missing, empty and
  malformed permit files, live rows, legacy and unknown providers.
- **256 drain decisions** cross four triggers, eight queue or failure
  categories and eight conditions, including 86,399 versus 86,400 seconds
  and four versus five previous attempts.
  Separate [queue tests](../../macos/JotCore/Tests/JotCoreTests/RetryQueueTests.swift)
  cover pending and active model repairs across two stalled admissions,
  a switch of provider, an empty pass, a blocked service, a fresh refusal
  and a credential change intended for a different service.
- **168 retention cases** vary the policy, transcript, partial flag, silent
  status and seven forms of agreement or disagreement with the file.
  Swift checks both CAF and FLAC paths.
- **48 ring schedules** append two packets while two earlier packets are
  out of the ring. They vary accepted prefixes and include packets larger
  than the ring. A second drain after failure exercises ring accounting.
  The production send loop stops on failure.

The runner also uses Swift-regenerated [shared vectors](../../shared/vectors)
for triage, retry dispositions, trigger order and retention. It replays
[324 sweep and reindex orders](../reconciliation/cases.py), [60 retry and
edit schedules](../deletion/cases.py), [150 evidence traces and 1,681
notice pairs](../learning.py), 160 insertion checkpoint combinations,
[18 retry outcomes](../hud/Receipts.swift) and the [History save callback](../deletion/mac.py).
Some distinct Swift inputs share one abstract example. The History probe
checks trimming in Swift. Lean checks the corresponding trimmed inputs. An immutable temporary metadata file separately reproduces a refused
write in the real store.

## Limits and failure controls

- The proofs apply to the stated models. They trust the event projection,
  Swift extraction, fixture translation and toolchains. IDs stand for
  distinct sessions or saved edits. Reads, writes and callbacks are ordered
  at the modeled boundaries. Reindexing projects durable values in the
  revision model. The Swift tests check actual file and index behavior.
- Cancellation needs a durable marker, successful revocation or a completed
  final save. If all three fail and a valid permit remains, the model still
  admits recovery. Permission to retry and the one-slot limit concern one
  scan. There is no global bound on HTTP calls. Offline and account-wide
  refusals do not spend a row attempt. A manual retry starts a new budget.
- The stream assumes one producer and sender, one append per durable packet
  and correct acknowledgements. Byte equality cannot establish transcript
  completeness at the server. A clipboard read cannot identify the reader.
  Return is an attempted keystroke. The model cannot guarantee actual focus
  between the last check and OS delivery.
- Learning assumes monotone time and no eviction of the tracked keys or
  refusals. The single-entry Undo model assumes a valid learning notice.
  It cannot detect an intervening edit that restores every field exactly.
  Neither notice delivery to a person nor hardware behavior is proved.

Disposable copies failed after allowing slot reuse, ignoring cleaned text
during purge, admitting an expired retry, ignoring correction IDs, reversing
packet order, removing the field-change guard, expiring evidence at exactly
30 days, dropping older Undo fields, publishing a refused save or giving a
partial retry the success cue. The original Mac save probe also reproduced
the refused-write display failure before the controller returned its result.
