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

## Mac preview fidelity

[TranscriptDiff.removals](../../macos/JotCore/Sources/FormattingPipeline/TranscriptDiff.swift)
checks the text left after the animation against the final words.
[CorrectionView](../../macos/App/Sources/HUD/CorrectionView.swift) also uses
that surviving text as its accessibility label. Previously seven of twelve
replacement or addition cases showed misleading text. For example, the
preview could show `use 50` for `use 50 %` or `use C++` for `use C#`.

Word alignment still ignores punctuation. The separate display check
keeps standalone symbols and punctuation inside identifiers, while
allowing changes in case, spacing and sentence punctuation. A mismatch
skips the animation. The [coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
still supplies the full final transcript. Either input exceeding 4,096
UTF-8 bytes or 256 tokens also skips animation to bound work on the UI
thread. The replay checks segments during insertion for twelve changes
and four filler-only controls. It does not measure pixels or VoiceOver.

### Leading whitespace in the diff helper

Previously 100 of 125 combinations lost leading whitespace. The first
token now owns the leading whitespace, and each word keeps its trailing
whitespace. Joining the runs must reproduce the original UTF-8 bytes.
This checks the display helper in isolation. The cloud
[live receive loop](../../macos/JotCore/Sources/TranscriptionClient/Live/LiveTranscriptionSession.swift)
already trims the preview.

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

[prove.py](prove.py) checks 16 arithmetic obligations, four negative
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
symbolic checks should pass. The Mac regression tests should pass.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.text.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'TranscriptDiffTests|TranscriptVerificationTests|TextPipelineVerificationTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*CleanupVerificationTests' --minimum-expected-tests 3)
```
