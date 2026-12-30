# Words on screen

Hints belong to the dictation that requested them. A late answer from an
older window must never replace the terms for a newer dictation. The
[Mac app](../../macos/App/Sources/DictationController.swift) connects the
collector to the coordinator. The [Windows composition root](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
currently leaves the optional reader unset. Windows checks exercise the
Core callback with a test reader.

## Combined title and field budget

[ScreenTextReader.read](../../macos/JotCore/Sources/Learning/ScreenTextReader.swift)
limits the text passed to ranking to 6,000 UTF-16 units, including the
separator. This conservatively counts the [privacy limit](../../docs/PRIVACY.md#words-on-screen).
Accessibility supplies the title as a whole string, so the limit cannot
bound the size of that response. The reader discards an oversized title
intact to avoid exposing a fragment of a secret. It skips field access if
there is no room, limits range requests and whole-value fallback to the
remaining allowance, and rejects oversized field replies.

The original reader exceeded the limit in 10 of 20 ASCII pairs. The probe
now checks 35 pairs including emoji titles, plus decomposed accents with
known and unknown cursor bounds, secure input, unreadable fields and an
oversized response. Disabled collection must make no application lookup.

## Reader, ranking and selection

[The Mac probe](mac.py) compiles the original reader and the
[collection loop](../../macos/JotCore/Sources/Learning/ScreenVocabulary.swift)
against [synthetic windows](Reader.swift). No Accessibility framework is
linked into the probe. It drops one log statement, supplies a pre-ranked
list, and substitutes a dictionary, settings and a lexicon. The
[Swift tests](../../macos/JotCore/Tests/JotCoreTests/ScreenVerificationTests.swift)
exercise ranking and the real Dictionary separately.

- 88 range decisions check the tail of a visible range and the fallback
  around a cursor. With unknown field length the simulated app rejects a
  request past the end. The reader retries up to the cursor.
- 300 collection cases vary candidate count, the spacing of technical
  identifiers among ordinary words, whether the setting is enabled and
  whether a target process is available. Boundaries include 16 per chunk,
  30 accepted hints and 200 candidates.
- 7,812 ranking cases cover every sequence of zero through five tokens
  from `sable`, `Sable`, `nori`, `CodeKit` and `File`, with two exclusion
  sets. The independent expectation groups occurrences by spelling and
  scores each group by frequency plus a casing bonus. The most recent
  occurrence breaks ties. A scripted lexicon accepts both `file` and
  `codekit` as ordinary words. Of those two, only the technical identifier survives.
  Thirteen additional lengths test the two output caps.
- 720 cases per [Mac](../../macos/JotCore/Sources/Settings/DictionaryStore.swift)
  and [Windows](../../windows/src/WhisperJot.Core/Settings/DictionaryStore.cs)
  store check reservation of up to 30 slots in a 100-term request. The
  oracle allocates slots to starred terms, then screen terms, then
  unstarred terms. It emits Dictionary terms first and truncates by bytes.
  Test terms each cost four UTF-8 bytes plus one separator, including a
  non-ASCII screen term. A reserved slot alone cannot guarantee that a
  term fits the byte budget.

## Delayed answers

[The schedule generator](cases.py) fixes three starts in order, cancelling
A and B and finalizing C. Each reader can answer once at any point after
its start. The letters `a`, `b` and `c` mark delivery. The symbols `-`
and `+` distinguish the two cancellations and `!` marks sending C. The
80 orders exhaust this event model. C should send exactly its own hints
when `c` precedes `!`, and none otherwise.

The Swift fixture gates each reader and awaits the corresponding live
getter to observe completion. It checks which terms reached the
[Mac batch request](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift).
A separate case lets the 250 ms live wait expire before releasing the
current reader and checks that batch transcription still receives the
hints. The [Windows fixture](../../windows/tests/WhisperJot.Core.Tests/Session/ScreenVerificationTests.cs)
pumps the owner dispatcher after each event in the
[C# coordinator](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs).
The schedules abstract each start through microphone readiness and each
final send through transcription completion. They do not enumerate internal
suspensions or model a native Windows reader.

A disposable copy allowed any reader to update the current session.
Both coordinators then delivered stale terms in exactly the 24 orders
predicted by the model. For example, in `A-B+Ca!bc`, A finishes reading
after C begins, and C uploads A's terms before its own arrive. Reserving
one slot too many also broke the starred-term tests on both platforms.
Reducing the candidate cap from 200 to 199 broke the Swift boundary check.

## Symbolic checks and limits

[The Z3 checks](prove.py) cover 20 obligations for range bounds, the
ranking order, loop progress and term caps, reservation, byte accounting
and preservation of session ownership on callback delivery. These assume
valid UTF-16 offsets, representable arithmetic, a distinct last position
per folded spelling and serialized delivery with fresh session IDs.
The slot model allows either 100 or 1,000 terms, with at most 30 distinct
extras. It proves the slot guarantee before truncation. Five negative
controls check title overflow, frequency-only ranking, resetting the
allowance every chunk, displacing starred terms and stale delivery.

These checks do not establish native Accessibility behavior, arbitrary
Unicode tokenization, real spell-checker decisions, timing on a busy UI
thread, concurrent settings edits, or how providers use hints. All screen
content was synthetic. No real window was read.

## Reproduction

Run `./scripts/verify.sh`, or run the following from the root with the
.NET 10 SDK on the path.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.screen.prove
export JOT_SCREEN_CASES="$(python3 verification/screen/cases.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'ScreenVerificationTests|ScreenVocabularyTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*ScreenVerificationTests' --minimum-expected-tests 2)
python3 verification/screen/mac.py
```
