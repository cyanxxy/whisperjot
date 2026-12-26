# Transcript cleanup and preview fidelity

The tests use scripted recognition and cleanup results. They establish
how the app handles the supplied text. They cannot estimate how frequently
a particular speech model produces it. No model is downloaded and no
request goes to a real service.

## Mac local cleanup can change a negative value

Give a local recognizer the scripted result `-17 degrees. Subtitles by Amara.org`.
The expected transcript is `-17 degrees.`. In both the local batch and live
replays the insertion spy receives `17 degrees.`. The raw and cleaned fields
in History both lose the sign. Rebuilding the index still shows the
positive value.

[LocalTranscriptHygiene.strip](../../macos/JotCore/Sources/FormattingPipeline/LocalTranscriptHygiene.swift)
finds the start of the credit correctly. It then trims the join punctuation
from both ends of the retained text. An ASCII hyphen at the start is in
that character set. A mathematical minus sign (U+2212) is outside the set.
Both the [batch wrapper](../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineTranscriptionService.swift)
and [live reconciliation](../../macos/JotCore/Sources/SessionCoordinator/LiveTranscribing.swift)
run this cleanup before returning the raw transcript.

The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/TranscriptVerificationTests.swift)
exercise 13 credits, eight prefixes, four joins and two case forms. Of 832
inputs, 264 changed the spoken prefix. These are all three ASCII
hyphen-prefixed samples across the 11 long credits, four joins and two
case forms. All 13 whole-credit and 13 non-final-credit checks and all
169 ordered pairs of credit phrases behaved as specified. The two
scripted paths also check a positive number and a mathematical minus as
controls. The live fixture supplies matching accepted-byte and frame
counts. The batch fixture wraps test text in the production local engine
wrapper. Neither test runs native inference.

## Mac preview can disagree with the inserted value

[TranscriptDiff.removals](../../macos/JotCore/Sources/FormattingPipeline/TranscriptDiff.swift)
is meant to animate only deletions. The [coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
publishes the segments from an interim transcript and the final words.
[CorrectionView](../../macos/App/Sources/HUD/CorrectionView.swift) collapses the
cut segments and uses the joined surviving text as its accessibility label.

For example, the interim text is `um use 50` and the final text is
`use 50 %`. The insertion spy and History receive the correct final text.
The surviving segments read `use 50`. A standalone percent sign has
no letters or numbers, so the comparison ignores it. The comparison
also ignores punctuation inside nonnumeric identifiers, allowing the
surviving segments to read `use C++` while the inserted string is `use C#`.

Seven of twelve replacement or addition cases produced a misleading
projection. Five involved separate symbols and two involved identifiers.
The other five suppressed the animation, including a change from
`1.50` to `150`. Four ordinary filler removals showed the intended words.
The check observes the segments during insertion. Actual SwiftUI display
depends on publication timing and the user's motion settings. It does
not measure rendered pixels or VoiceOver output.

### Leading whitespace in the diff helper

In 100 of 125 whitespace combinations, joining the runs did not reproduce
the verbatim input. Every failure had leading whitespace before the first
word. The tokenizer encounters an empty word and no previous token, then
clears the whitespace. This is a component-level violation of its raw
round-trip contract. The cloud [live receive loop](../../macos/JotCore/Sources/TranscriptionClient/Live/LiveTranscriptionSession.swift)
already trims the preview. The check does not demonstrate loss of an
inserted word through this path.

## Windows optional cleanup can change meaning

The current working tree uses [ValidationGate](../../windows/src/WhisperJot.Core/Formatting/ValidationGate.cs)
on Windows when the optional cleanup pass is enabled. The Mac version
of that gate in this checkout is under tests. These Windows findings
apply to the optional second pass with a scripted response.

The [Windows tests](../../windows/tests/WhisperJot.Core.Tests/Transcription/CleanupVerificationTests.cs)
run a fake first engine and an in-memory HTTP handler through the real
[cleanup pass](../../windows/src/WhisperJot.Core/Transcription/GeminiCleanupPass.cs),
service, session coordinator, History index and insertion spy. The
[cleanup prompt](../../windows/src/WhisperJot.Core/Formatting/PromptV1.cs)
asks to preserve the speaker's words. The tests use direct statements
without corrections, fillers or configured word replacements.

### Numeric changes

Use the frame `The reported value is … today.` with eight representations
that change the value, unit, currency or sign. In all 56 unequal pairs the
gate accepted the changed value. The eight identical controls passed.
The original string survived in the raw History field. The cleaned field
and insertion spy received the changed answer.

The gate checks word-count ratios, containment and trigram overlap. Two
unchanged surrounding words already suffice for the containment threshold
when the replacement adds at most two new numeric tokens. Some signs and
units disappear from the content-word representation altogether. The
trigram check rejects only when containment is also low.

### Removing one occurrence of a negation

Start with `We will not call. We will not write. We will sign.` and supply
`We will not call. We will write. We will sign.` as cleanup. The gate
accepts the reversal of the second clause. Its set difference cannot see
that one occurrence of `not` disappeared while another survived.

The tests cover all combinations of three clauses in which each negation
is absent, retained or removed, once for `not` and once for `never`.
All 16 unchanged controls passed. All 14 cases removing the last occurrence
fell back to the original text. All 24 cases retaining at least one
occurrence while dropping another delivered the changed assertion.

## What the proof covers

[prove.py](prove.py) checks 15 arithmetic obligations, four negative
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
  classify the short-credit rule and the effect of trimming both ends.
  The gate checks assume no answer-pattern or self-reference rejection
  and no explicit self-correction. They reason about exact integer token
  counts and set membership, without modeling arbitrary natural language.
- **Automatic disabling.** The model and 36 .NET schedules check three
  rejected responses with both time intervals chosen from zero, one hour,
  twelve hours and a day plus or minus one tick or exactly one day.
  Inside 24 hours cleanup switches off. At exactly 24 hours the oldest
  rejection expires. The tests reopen the real temporary settings file
  and verify that re-enabling clears the rejection history.

## Reproduction

Run `./scripts/verify.sh`, or run each command below from the root. The
symbolic checks should pass. The native tests currently report the five
issues above.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.text.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'TranscriptVerificationTests|TextPipelineVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*CleanupVerificationTests' --minimum-expected-tests 3)
```
