# Mac dictation verification

Run `./scripts/verify-dictation.sh` from the repository root with the
[Mac toolchain](../../AGENTS.md), Python 3.9+ and [Lean 4.37.1](../hud/README.md#running-lean).
Run Swift suites one at a time. Dictionary tests save and restore the
test host's preferences. The editor uses a separate temporary suite.

The runner checks 15 [session](../session/README.md), 9 [pill](../hud/README.md),
59 dictation, 130 [reliability](../reliability/README.md),
84 [lifecycle](../lifecycle/README.md) and 33 [service selection](../selection/README.md)
theorems. Together the six groups audit 330 Lean theorems. The dictation
[checker](check_lean.py) also checks 1,953 distinct concrete equalities
by reduction. Multiple Swift cases can share an equality, for instance
when two sources have the same priority. The [Lean runner](../lean_check.py)
rejects warnings and audits each named theorem for unexpected axioms.

The same generator supplies the [Swift tests](../../macos/JotCore/Tests/JotCoreTests/DictationProofVerificationTests.swift)
and [offscreen HUD probe](../hud/mac.py). Native cases check agreement at
the stated boundaries. The theorems apply to the models. The translation,
input classifications, compilers and extraction of app methods are trusted.

## Checking the coordinator under optimization

The 0.4 release check exposed 13 assertions in seven tests that sometimes
inspected the coordinator too early. Eight calls to
[Task.yield](https://developer.apple.com/documentation/swift/task/yield%28%29)
can finish before a capture worker returns. A late stop can then read a
later fixture's duration. These tests must act on the following events.

- Hold the response until the scripted service has actually received
  the request. While it is held, exercise a second stop, a key press,
  an accidental chord and Esc. Verify the in-flight state, coaching,
  exactly one stop and request, no early typing and the intended result.
  Cancelling must keep the original duration and never insert a late reply.
- After checking immediate cancel feedback, observe teardown completion
  before reusing a microphone. Match the short discard to the correct
  ID and confirm the long cancellation on disk. A missing stop fails.
- When a live microphone dies during speech, wait for the level and the
  stop. A trailing level subscription must fail the test even if the
  microphone eventually stops. A quiet key release must also skip that
  subscription. A normal release during speech must take it.

Use explicit events or predicates. Time bounds detect a missing event.
No sleep or fixed yield count should decide the order in these cases.
Run both debug and optimized tests against the same source. The
optimized test build uses `-Xswiftc -enable-testing` for `@testable`
imports. The shipping app is built separately.

All 78 coordinator tests passed three consecutive optimized runs. In
a disposable copy, forcing trailing capture on every release made the
quiet and dead-microphone checks fail while the speaking control passed.

## Dictionary

In [Dictionary.lean](Dictionary.lean) each ranked entry for one folded
key is a term, a spelling rule or unrelated. `protectedSuffix` and `userPriority` show that a user claim
anywhere suppresses guesses, as does a higher-ranked term for the
remaining rows. Explicit aliases keep their order. `firstExplicit` and
`casingFallback` put explicit corrections ahead of casing. Swift checks
576 combinations of two aliases, optional term ownership, learned flags,
stars and source. These exercise the store, its ranking, the whole emitted
rule list and the winning replacement.

The phrase model chooses among nonempty literal prefixes. `longest` and
`firstTie` establish the longest match and priority on ties. `singlePass`
and `sufficient` show that scanning continues on the remaining original
tokens and one step per input token suffices. The two opposite rule
orders include duplicate, overlapping and expanding rules. All inputs of
length zero through four over `a`, `b`, `a_b` give 242 Swift comparisons.
This assumes exact token boundaries. ICU matching, arbitrary Unicode,
case propagation and the sequential fallback after regex compilation
failure are outside that proof.

[editor.py](editor.py) compiles the add, edit, cancel, search, reload and
four row actions from DictionaryView with the Swift stores and replacement
engine. [Editor.swift](Editor.swift) crosses eight terms, six spellings
and four starting conditions (add or edit a manual, imported or learned
entry). The 192 cases check rejection feedback, draft preservation, the
60-character boundary, saved identity, explicit casing, search, subsequent
replacement and removal. The probe substitutes the lexicon, state storage
and feedback timer. It invokes handlers directly. Focus, notification
timing, real clicks, concurrent edits and file pickers remain open.

### Vocabulary limits

[Vocabulary.lean](Vocabulary.lean) starts with the ranked, sanitized and
deduplicated terms. `allocation` proves that when there are at most 30
screen hints, starred terms get first claim on the available slots, hints
get the next claim and the remaining slots go to other Dictionary terms.
The output still lists the selected Dictionary entries before any hints.
`byteLimit`, `orderedPrefix` and `maximal` show that the result is the longest
prefix fitting the budget, charging UTF-8 length plus one per term.
`stableStars` proves that adding hints leaves exactly the same affordable
starred prefix even when the stars alone exceed the byte budget.

Swift checks 128 allocations near the 100 and 1,000 term caps and 708
byte budgets and priority combinations with mixed-width terms. The model
assumes correct input ranking, byte lengths and deduplication. The byte
budget covers vocabulary strings only. JSON and audio have separate limits.

## Transcription and submission

[Delivery.lean](Delivery.lean) starts at the live transport verdict.
`wholeAudio` requires two bytes per frame, nonempty final text and an
accepted language to bypass batch for ordinary live answers. `fallback`
and `independent` separate batch selection from authoritative live
decisions. An explicit SMART clear leads to validation failure. A speech
veto prevents delivery. When the veto contradicts a plausible Live answer,
`disputedKept` preserves the audio for manual Retry. The rejected words
never become the transcript. `callbackGate` and `submitExactly` require a current
reply during transcription for insertion, and complete text with intact
capture for automatic Return permission.

The 392 coordinator runs cross seven stream paths, fourteen batch answers
and four capture conditions. Those conditions are clean, route marker at
zero, lost opening audio and a later gap. The tests drive a speculative
preview before releasing the key, finalize twice and compare request and
insertion counts, raw and corrected metadata, model identity, warnings,
submission permission and terminal state. The rules map alpha to Bravo
and Bravo to Charlie so applying the Dictionary twice changes the answer.
A fake recorder supplies the frame count. The live helper checks ordinary
finals. The clear verdict and batch service are scripted. No microphone,
vendor, OS input or real audio persistence is involved. See the separate
[transport checks and late-final risk](../README.md#live-audio-and-completion).

### Second attempts and recording retention

[Batch.lean](Batch.lean) follows a first dictation through the duration
gate, detector, second chance, coordinator and session reducer. `requests`
characterizes exactly when the engine gets zero, one or two logical attempts.
`emptyEvidence` and `discardExactly` prevent deletion as silence after a
positive detector verdict or a rejected language once the clip is admitted.
`submitFromBatch` connects the selected answer to submission permission.
A partial result can be inserted for review without authorizing Return.
`offlineStable` and `offlineDiagnosis` connect a failed resend to its queue
receipt and remembered key problem.

The [Swift replay](../../macos/JotCore/Tests/JotCoreTests/SpeechDecisionVerificationTests.swift)
checks the [44 speech fixtures](../speech/cases.py) and 504 combinations
at 7,999 and 8,000 frames. It crosses two levels, three detector verdicts,
six first answers and seven second choices, including deterministic local
recognition. It checks request counts, retained samples, History after
reindexing, insertion, partial warnings and permission to submit.

The model assumes nonzero 16 kHz audio above digital silence, no room
estimate, noise handling disabled and no capture interruption. It abstracts
the detector and language decisions. A logical attempt can include transport
retries and vocabulary fallback. The proofs cover decisions in memory.
The Swift checks exercise working temporary storage.

## Session ownership

`restartIsolates` and `eraseRetired` prove that removing every tagged
reply from a retired session preserves the final owner and reducer state
over any finite history. Each accepted start gets a fresh ordinal in
place of a UUID. The model assumes serialized events and correctly tagged
callbacks. It cannot establish which task the runtime resumes.

`opportunityStep` bounds future submission grants for one particular
generation. `oneGrantPerSession` allows at most one even across arbitrary
later starts. `cancelRevokes` proves zero further grants for a cancelled
generation. The proof counts every eligible complete answer as if capture
were intact, including ones a gap would actually inhibit.

The Mac coordinator cancels two transcriptions, starts a third, then
releases all three replies in all six orders. Each old reply independently
returns complete text, partial text or an authentication error. Lean checks
the final state and grant counts for all 54 schedules. Swift checks that
only the third answer can populate the current folder, insert, authorize
Return or update Paste Last. Both older folders stay cancelled. Persistence
after a failed write and callbacks other than these replies are separate
obligations.

## Menu and pill

`replyReceipt`, `errorReceipt`, `deliveryReceipts` and `insertionReceipt`
connect the reducer to the reported result. Only successful insertion
earns an insertion badge. `persistent` and `clearGate` keep an earlier
key or model diagnosis across unrelated failures, cancellations, queued
recordings and silence between settings changes.

[Menu.lean](Menu.lean) proves when the lazy key lookup can run, when setup
is complete and when a limited grant can be displayed. At rest an
unresolved key or model error overrides a limited grant's information
line. The action for editing that grant survives. `stopExactly` checks
menu availability against the reducer's actual finalize transition.
`pillAgreement` connects listening and processing to the pill, and
`staleNotification` protects a newer recording's hotkey state. Swift
replays 24 setup cases with a counted key lookup and checks all 21,952
previous, observed and live state triples.

[Receipts.swift](../hud/Receipts.swift) projects 28 states with three
prior diagnoses, six setup contexts (ready and every setup gap)
and two display profiles. One profile has the dot, offline
queue and ordinary silence. The other hides the dot and uses sleep and
noisy-room messages. The 1,008 cases check the real controller decisions,
menu icon, status line, Stop, SwiftUI state, accessibility text and
selected cues. Failure copy uses a configured Gemini fixture. These
are single-state observations without pending notices or correction holds.
[Other HUD checks](../hud/README.md) cover timers and warning sequences.
VoiceOver delivery, physical focus, actual permission reads and service
changes remain outside the replay.

## Negative controls

In disposable copies, allowing older callback tags failed the Lean checks.
Removing the user-claim guard failed the Swift Dictionary comparisons.
Allowing automatic Return unconditionally failed 52 delivery comparisons.
Replacing interrupted delivery with a copy confirmation failed 18
offscreen receipts. Lean also rejected letting hints evict stars, moving
the resend threshold above 8,000 frames, discarding detected speech on
empty replies, dropping the live-state check on a hotkey reset and reusing
the previous generation. For a repeat, change only the scratch sources,
inspect the failing property, then rerun the unchanged suite.
