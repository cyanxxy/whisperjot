# Transcript cleanup and preview fidelity

The tests use scripted recognition and cleanup results. They establish
how the app handles the supplied text. They cannot estimate how frequently
a particular speech model produces it. No model is downloaded and no
request goes to a real service.

## Mac local cleanup preserves the leading sign

A scripted local recognition of `-17 degrees. Subtitles by Amara.org`
previously delivered `17 degrees.` to insertion and both History fields.
[LocalTranscriptHygiene.strip](../../macos/JotCore/Sources/FormattingPipeline/LocalTranscriptHygiene.swift)
now removes join punctuation only at the end of the retained prefix.
Both the [batch wrapper](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineTranscriptionService.swift)
and [live reconciliation](../../macos/JotCore/Sources/SessionCoordinator/LiveTranscribing.swift)
run this cleanup before returning the raw transcript.

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/TranscriptVerificationTests.swift)
exercise 13 credits, eight prefixes, four joins and two case forms. The
old two-sided trim changed 264 of 832 inputs. The tests require all
prefixes to survive and check whole credits, non-final credits and 169
ordered pairs. Batch and live replays check ASCII hyphen, mathematical
minus and positive values at insertion and after rebuilding History.

The [Windows filter](../../windows/src/WhisperJot.Core/Formatting/LocalTranscriptHygiene.cs)
has the same short-credit and single-pass rules. Its [unit tests](../../windows/tests/WhisperJot.Core.Tests/Formatting/LocalTranscriptHygieneTests.cs)
replay the 832 joins and 169 ordered pairs, including leading signs and
whole-credit controls. These tests exercise the helper in isolation.

## Mac preview fidelity

[TranscriptDiff.removals](../../macos/JotCore/Sources/FormattingPipeline/TranscriptDiff.swift)
checks the text left after the animation against the final words.
[CorrectionView](../../macos/App/Sources/HUD/CorrectionView.swift) also uses
that surviving text as its accessibility label. Previously seven of twelve
replacement or addition cases showed misleading text. For example, the
preview could show `use 50` for `use 50 %` or `use C++` for `use C#`.

Word alignment still ignores punctuation. The separate display check
keeps standalone symbols and punctuation inside identifiers, while
allowing changes in case, spacing and sentence punctuation. Surviving
runs take their exact text from the final answer. A mismatch or ambiguous
token count skips the animation. The [coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
publishes the text and runs together. Either input exceeding 4,096
UTF-8 bytes or 256 tokens also skips animation to bound work on the UI
thread. The replay receives the correction on the main queue and checks
it after teardown for twelve changes, four filler-only controls and a
capitalized question. It does not measure pixels or VoiceOver.

### Leading whitespace in the diff helper

Previously 100 of 125 combinations lost leading whitespace. The first
token now owns the leading whitespace, and each word keeps its trailing
whitespace. Joining the runs must reproduce the original UTF-8 bytes.
This checks the display helper in isolation. The cloud
[live receive loop](../../macos/JotCore/Sources/TranscriptionClient/Live/LiveTranscriptionSession.swift)
already trims the preview.

## Windows optional cleanup can change meaning

The [Windows gate](../../windows/src/WhisperJot.Core/Formatting/ValidationGate.cs)
now rejects the changed quantities and negations below. Its Swift
counterpart is a test oracle for the optional Windows tone pass.

The [Windows tests](../../windows/tests/WhisperJot.Core.Tests/Transcription/CleanupVerificationTests.cs)
run a fake first engine and an in-memory HTTP handler through the real
[cleanup pass](../../windows/src/WhisperJot.Core/Transcription/GeminiCleanupPass.cs),
service, session coordinator, History index and insertion spy. Each reply
has a successful `STOP` finish reason. After reindexing, the tests check
the raw and cleaned fields, insertion and the saved model identifier.
Only an accepted reply may add the cleanup model to that identifier, even
when the original and the proposed text are identical.

### Numeric changes

The frame `The reported value is … today.` has eight variants that change
the value, unit, currency or sign. Previously all 56 unequal pairs passed
the similarity thresholds. The gate now checks ordered quantities before
acceptance. All 56 must fall back and all eight identical controls must
pass. The next word can be a unit, so changing it can also cause fallback.

### Removing one occurrence of a negation

Start with `We will not call. We will not write. We will sign.` and supply
`We will not call. We will write. We will sign.` as cleanup. The previous
set comparison missed the second loss whenever another `not` survived.

The tests cover all combinations of three clauses in which each negation
is absent, retained or removed, once for `not` and once for `never`.
All 38 removals must fall back, including the 24 that a set comparison
missed. All 16 unchanged controls must pass. The gate compares the
surrounding words after normalizing fillers and contractions. This can
reject a legitimate rewrite elsewhere in a negated transcript.

The [shared vectors](../../shared/vectors/validation-gate.json) also cover
moving a negation, swapping amounts, changing units, explicit corrections
and number words. The [hand-authored corpus](../../shared/eval/README.md)
checks accepted multilingual cleanups independently. These cases do not
establish preservation of meaning for arbitrary speech.

## What the proof covers

[prove.py](prove.py) checks 19 symbolic obligations, six negative
controls and two witnesses with Z3.

- **Ordered alignment.** A common subsequence can skip either first token
  or match two equal nonempty keys. Removing one head can eliminate at
  most one matched token. Thus the diagonal optimum plus one dominates
  both possible skips for a matching pair. The symbolic checks use those
  bounds to show that traceback preserves the initial score in matches
  already taken plus the remaining score. The sum of the two remaining
  lengths strictly decreases. At an empty side the remaining score is zero.
- **Segments.** Coalescing preserves coverage of the token bytes supplied
  to it. Tokenization is a separate boundary, as the whitespace case shows.
  The native oracle generates all subsequences by deleting positions,
  independently of the dynamic-programming table. It checks every pair
  of sequences of length zero through five over `a`, `b` and punctuation
  with an empty key. All 132,496 pairs matched an optimal ordered
  subsequence and produced the expected coalesced runs.
- **Cleanup.** The suffix checks assume the credit has been matched. They
  check the short-credit rule and trailing trim, retaining the old
  two-sided trim as a counterexample.
  The gate model keeps the former set-based counterexample and similarity
  bounds. It also checks negation position for three fixed clauses and
  order for two extracted amounts. Tokenization, unit recognition and
  correction detection are outside these symbolic checks.
- **Automatic disabling.** The model and 36 .NET schedules check three
  rejected responses with both time intervals chosen from zero, one hour,
  twelve hours and a day plus or minus one tick or exactly one day.
  Inside 24 hours cleanup switches off. At exactly 24 hours the oldest
  rejection expires. The tests reopen the real temporary settings file
  and verify that re-enabling clears the rejection history.

## Reproduction

Run `./scripts/verify.sh`, or run each command below from the root. The
symbolic checks should pass. The Mac regression tests should pass.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.text.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'TranscriptDiffTests|TranscriptVerificationTests|TextPipelineVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*CleanupVerificationTests' '*ValidationGateTests' '*CleanupEvalTests' \
  '*LocalTranscriptHygieneTests' '*ReplacementEngineTests' --minimum-expected-tests 50)
```
