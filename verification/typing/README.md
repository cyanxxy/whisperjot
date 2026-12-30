# Windows typing and paste delivery

The sections on focus changes, paste-only destinations and partial
acceptance record the original failures. The current adapter checks the
focused window and password verdict between batches, counts accepted
key-downs, and tries to complete a split surrogate pair immediately. The
recorder also refuses a release after a short paste or Shift+Enter and
checks the retry.

## Clipboard reads and writes

The [clipboard cases](ClipboardTests.cs) compile the production snapshot,
conditional write and restore methods with managed substitutes for Windows
calls. They change the sequence while rendering a delayed format, lock
the board immediately after the write, insert a competing copy after
each open and refuse a text write after clearing the board. The last
case checks both restoration and the typing fallback.

The probe compiles the owner queue and deadline logic too. A gated fake
owner pauses inside EmptyClipboard while the virtual deadline expires or
the caller cancels. Both temporary and permanent writes must roll back
before close. Another case expires the timer during close after a write
committed. The probe checks unreadable formats, enumeration errors,
incorrect text readback and a competing copy before a success receipt.
Removing rollback in a scratch copy caused seven cases to fail.

On a Windows PC, copy formatted text from Office, then dictate multiline
text into a plain editor. Check that the first paste succeeds and that
the original Office content is available again after the restore delay.
The portable checks cannot establish how a specific clipboard owner
handles delayed rendering or when an application consumes a paste.
In a disposable copy, sampling the revision before reading the formats
caused the delayed-rendering test to fail.

The [probe](windows.py) builds a temporary .NET project on macOS with
the production [typing adapter](../../windows/src/WhisperJot.Platform.Windows/SendInputKeyboard.cs),
[insertion ladder](../../windows/src/WhisperJot.Core/Insertion/InsertionCoordinator.cs)
and [Core batch splitter](../../windows/src/WhisperJot.Core/Insertion/TypingChunks.cs).
It replaces both native calls in [SyntheticInput](../../windows/src/WhisperJot.Platform.Windows/SyntheticInput.cs)
with [in-memory symbols and an event recorder](Recorder.cs). No real
keyboard, clipboard, system window, terminal or remote session is used.

## Focus changes after typing starts

1. Start a 33-character dictation in window A. Focus inspection approves A.
2. The first call delivers 32 characters. Move focus to B during the
   scheduled five-millisecond gap and make B's inspection result unknown.
3. The next call delivers one character to B without asking for B's
   verdict. The session records a successful insertion. History metadata
   keeps the full text.

This differs from the [retarget limit](../README.md#reproduce-the-windows-finding).
The first inspection here is correct. The destination changes after the
first batch has been sent. The adapter waits between calls but never
revalidates the foreground process. The
[Windows input record reference](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-keybdinput)
describes Unicode delivery to the foreground application. The test
assigns each accepted batch to the simulated foreground at that call.

The [C# tests](TypingTests.cs) hold the first destination fixed and check
every choice between A and B at subsequent boundaries for one through
seven batches. The seven stable schedules kept all words together.
All 120 schedules with a switch split the transcript. Three additional
replays use the session coordinator and reread the saved metadata.

| Input length in UTF-16 units | Units sent to A | Units sent to B | Saved status |
| ---: | ---: | ---: | --- |
| 33 | 32 | 1 | Inserted |
| 200 | 32 | 168 | Inserted |
| 201 with a busy clipboard | 32 | 169 | Inserted |

The 201-unit case enters the typing path only after the initial paste
cannot run. There is no claim about exactly when real applications process
queued input or the likelihood of a focus change.

## Paste-only destinations receive typed input

[AppQuirks.MustPaste](../../windows/src/WhisperJot.Core/Insertion/AppQuirks.cs)
classifies twelve terminal process names and two remote desktop or
virtual machine windows as destinations that require paste. The initial
choice respects this rule. The fallback after a failed paste calls the
typing adapter without consulting it again.

Each of the 14 process names was tested with five letters, a two-line
sample and 201 letters. All 42 available-clipboard cases pasted the text.
All 42 busy-clipboard cases attempted Unicode typing and reported insertion
when the simulated keyboard accepted the events. This contradicts the
application-specific paste rule even though the general Windows fallback
allows typing. The tests do not establish how a real terminal interprets
a line break or whether a remote client accepts the text.

## Conditional risks from partial acceptance

[SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput)
returns an event count and describes serial insertion within one call.
The following experiments assume a short count delivers exactly the first
reported events. They do not establish that Windows produces those short
counts or that a receiving control processes the prefix as modeled.

**Repeated text.** The adapter converts an event count to a Boolean. A
short call reports just the number of characters in earlier complete
batches. If one or more complete character pairs in the short call have
already landed, a successful retry repeats those characters.

With 65 letters the tests accept 1 through 31 complete down/up pairs of
the first or second batch. The remaining calls succeed. All 62 cases
repeat exactly the accepted prefix. With a first-batch short count the
ladder pastes the whole string. With a later short count it types the
suffix beginning at the last fully acknowledged batch boundary. In
contrast, all 728 controls refusing a whole batch at every possible
position for lengths 1 through 200 recover the text exactly once.

**Unreleased modifiers.** The paste path returns early if its press
sequence was only partly accepted. The four nonempty proper prefixes
across Ctrl+V, Ctrl+Shift+V and Shift+Insert leave a simulated modifier
down. Zero acceptance and complete acceptance leave no held key.
All seven short first release calls, including zero, were followed by
a successful second release and produced exactly one paste.

## Symbolic and native checks

[prove.py](prove.py) checks 24 arithmetic obligations with Z3. It uses
nonnegative UTF-16 lengths, positive batch sizes and well-formed UTF-16.
For an arbitrary cursor, the next boundary advances by one to the
requested width plus one. Only a CRLF or surrogate pair requires that
extra unit. Neither can start another such pair at its second unit.
For an arbitrary position the old prefix and new batch cover the extended
prefix exactly once. Strict progress and the final bound close the
argument for finite inputs. The separate Int32 addition check assumes
a width of 32 and length at most 2³¹ − 32.

Other obligations bound event counts, classify first and fallback
delivery, and describe partial-count duplication and foreground splits
for ordinary single-unit letters. Six controls require counterexamples
after breaking surrogate, CRLF, prefix coverage, key-down accounting, newline or paste-only
handling. The proofs concern the translated rules and do not show native
machine-code equivalence.

The C# recorder checks tagging, Unicode down/up pairing, Shift+Enter for
newlines and modifier order. It exercises every 16-bit code unit in 128
blocks of 512, pairing high and low surrogates, plus seven boundary
patterns at 66 offsets each. CR, LF and CRLF each become one line break.
The checks preserve code units, with that normalization. They do not
guarantee indivisible grapheme clusters, physical key state, OS delivery,
real application behavior or cross-process scheduling.

## Reproduction

Run `./scripts/verify.sh`, or run both commands from the repository root.
The portable suite has 11 keyboard cases and 15 clipboard cases.

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.typing.prove
python3 verification/typing/windows.py
```
