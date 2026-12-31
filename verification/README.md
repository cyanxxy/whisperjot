# WhisperJot verification

The [whole-app scope map](SCOPE.md) lists all six application targets,
the evidence for each user action and the remaining work.

Run `./scripts/verify-dictation.sh` for the [Mac dictation proofs](dictation/README.md),
[reliability checks](reliability/README.md) and [lifecycle checks](lifecycle/README.md).
It checks 330 Lean theorems, including the [service selection checks](selection/README.md), and replays the modeled decisions against Swift,
including History, live audio, insertion, learning and offscreen UI. It
requires no .NET or Z3. The [late-input regression](lifecycle/README.md#the-remaining-live-ordering-risk)
runs in the regular suite and the Mac replays.

Run `./scripts/verify.sh` from the repository root on an Apple silicon Mac
with the [project toolchains](../AGENTS.md), Python 3.9 or newer,
[Elan or Lean 4.37.1](hud/README.md#running-lean) and either uv or
`z3-solver==4.16.0.0` installed for `python3`. The runner uses uv to
fetch the pinned solver if needed. Lean and Z3 are only used for verification.
The [process-exit checks](durability/README.md) stop isolated child
recorders with SIGKILL and read the files in fresh processes.
The tests use synthetic input, temporary History stores and scripted
endpoints. They never need an API key or a microphone.

Run Swift suites one at a time, including in separate source copies. The
Dictionary uses the test host's standard preferences. Two simultaneous
test processes can see each other's temporary Dictionary entries.

**The original run recorded 96 findings and 15 conditional risks across both platforms.**
The table and case descriptions below preserve that baseline. For the fixes
checked since then, see the [GitHub issue checks](#github-issue-checks),
[macOS priority fixes](#macos-priority-fixes) and
[Windows reliability changes](../docs/design/windows/README.md).
The table records the original observations. Regular test runs omit
explicit fault cases and generated traces.

Counts group reproductions of the same behavior across platforms.
Several tests can demonstrate one finding. The conditional risks are
listed separately below the table.

| Area | Count | Original findings |
| --- | ---: | --- |
| [Settings during use](preferences/README.md) | 5 | On both platforms, an old cleanup can delete newer audio and a pending tap can lock after a settings change. Windows can apply a stale notification, replay a disabled switch incorrectly or confirm an incomplete Advanced save. |
| [Startup and settings](startup/README.md) | 3 | Windows can route a new dictation to Gemini when settings cannot be read. Replaying a deferred Dictionary addition can change its ID and lose later edits. Mac migration can leave recordings in the previous folder after a transient move failure. |
| [Windows startup and ownership](ownership/README.md) | 2 | The initial link can override a newer redirect. A late retry or recovery callback can change History after another process acquires the data folder. |
| [Windows headless](headless/README.md) | 2 | A key for a different provider can let the command start without a usable selected service. During startup recovery, Ctrl+C can leave the host accepting dictation and starting transcription. |
| [Sleep and lock](sleep/README.md) | 2 | Mac sleep can start a batch request immediately and insert the result after wake. A Windows hook refresh can post a release before the lock action, allowing typing after unlock. |
| [Hotkeys](#hotkeys-and-unexpected-recording) | 3 | A delayed timer can leave both apps recording hands-free. Windows can start dictation from a repeating Space or pass through repeats of a previously swallowed key after a hook interruption. |
| [Dictionary](#dictionary-edits-and-undo) | 3 | Undo can erase a later spelling edit or reverse a later casing choice on either platform. Windows can relearn a declined word in another Unicode representation. |
| [Learning evidence](evidence/README.md) | 4 | The 201st distinct removal drops the first refusal. Two casing variants can count twice in one observation. Windows can forget a removal or report a successful History wipe while evidence survives. |
| [Clipboard](#clipboard-races) | 3 | Both apps can lose a competing copy or send the paste key for the wrong content. Windows can also lose the original clipboard during a restore retry. |
| [Cancellation](#cancellation-followed-by-recovery) | 1 | Both apps can transcribe a cancelled recording after a failed metadata write. |
| [Windows microphone startup](reopen/README.md) | 1 | If a microphone or disk failure arrives before the startup confirmation, the app can keep showing Recording after it has stopped saving audio. |
| [Microphone input](mixing/README.md) | 3 | The Mac can discard a 400 ms recording after conversion. Repeated Float32 negative zeros can trigger the stuck-input detector. Windows can count a midstream dropout without saving a gap or warning the user. |
| [Capture gaps](capture/README.md) | 2 | Both apps can omit the warning after losing opening audio. Mac can then submit incomplete text. Windows can also timestamp a device restart too early when audio is still queued. |
| [Speech decisions](speech/README.md) | 2 | Both apps can discard a half-second recording after one unusable answer. Quiet recordings can also disappear after two unusable answers, even with a positive speech verdict or repeated language rejection. |
| [Retry durability](audio/README.md) | 1 | Both apps can report a successful retry and delete its recording even though reindexing will restore the previous transcript. |
| [History recovery and retry](reconciliation/README.md) | 3 | Losing metadata can leave two rows for one folder, trigger automatic requests for manual-only recordings, and let retries exceed the five-attempt limit. This includes recordings previously assigned to an on-device model. |
| [Playback and cached actions](playback/README.md) | 4 | Mac can hide Stop during playback or silently ignore player failures. Windows can still copy deleted words or name an outdated Retry service while refreshing History. |
| [History actions](history/README.md) | 2 | Both apps can offer Retry after retention removes the recording. Some queued rows promise an automatic retry even though the current queue skips them. |
| [Recording display](hud/README.md) | 4 | The Mac can hide Stop during hands-free recording or give an incomplete Undo label. Both apps can omit the three-second processing message. With animations off, the Windows timer can freeze between meter readings. |
| [Delivery and notices](presentation/README.md) | 2 | Both apps can report that text was copied when the write failed. A queued recording finishing can also erase a pending missing-words warning. |
| [Foreground process](#reproduce-the-windows-finding) | 1 | Windows can send input to an unchecked process after repeated focus changes. |
| [Windows typing](typing/README.md) | 2 | A change of focus between batches can split a transcript across two windows. A busy clipboard can also trigger typing in destinations marked paste-only. |
| [Mac transcript cleanup and display](text/README.md) | 3 | Removing a subtitle credit can strip a leading minus sign. Preview segments can omit symbols or show the wrong identifier. The diff helper loses leading whitespace. |
| [Windows optional cleanup](text/README.md#windows-optional-cleanup-can-change-meaning) | 2 | The validation gate accepts scripted changes to numeric values and can miss the removal of one of several negations. |
| [Model downloads](downloads/README.md) | 2 | Repeated short full-body responses can keep both installers requesting the same bytes. An old Mac progress callback can change the progress shown for the next attempt. |
| [Model imports](models/README.md) | 5 | Windows can list incomplete headers, keep a wrong same-size copy, leave an unlisted file after a failed manifest write, show an old name or leave an unmatched file when removal overlaps re-import. |
| [Paste Last and History Copy](repaste/README.md) | 3 | The Mac menu can reuse superseded or individually deleted words under the current-row interpretation. A refused Mac History copy can empty the board. Windows can publish a stale search after a newer keystroke. |
| [Runtime ownership](runtime/README.md) | 2 | A change of model during recognition can give History the wrong model ID on either platform. Windows can miss idle unloading if the timer fires during speech detection. |
| [Mac encoding](encoding/README.md#short-mac-flacs-can-contain-no-audio) | 2 | Recovery can send a short FLAC without audio frames. The Meta duration helper also overcounts 24 kHz WAV input. |
| [Windows upload requests](encoding/README.md) | 2 | JSON escaping can exceed Gemini's local size ceiling. A model change during OpenRouter encoding can send a format intended for a different model. |
| [Gemini continuations](continuation/README.md) | 2 | Windows can resend audio after the interaction deadline. Equivalent spellings of an accented letter can produce different word spacing across replies. |
| [Request timing](timing/README.md) | 2 | Esc during a Mac rate limit wait can still lead to another upload attempt. Both clients call the send routine if an admitted wait wakes with no time left. |
| [Buffered provider replies](replies/README.md) | 3 | Both clients can silently drop Microsoft phrase entries. Windows can accept the first value of an incomplete response and repeat Meta format refusals until the retry budget runs out. |
| [Language hints and retries](hints/README.md) | 4 | Both apps resend unsupported media. Windows can repeat an unchanged request or drop smart mode without adding a hint. A Mac settings change can replace the second part of a transcript. |
| [Words on screen](screen/README.md) | 1 | The Mac reader can exceed the documented 6,000-character limit by adding the window title to an already full field excerpt. |
| [Dictionary files](portability/README.md) | 4 | A restore can disable a learned correction or change legacy casing. Different Unicode comparisons can merge two rows during transfer. Windows can confirm an import that disappears on reopen. |
| [History edits and deletion](deletion/README.md) | 4 | Retry can overwrite a fix that restored the original wording. A retry notice can refer to a deleted row. The Mac can show a rejected correction. Windows can miss the confirmation before replacing newer text. |

Fifteen risks depend on external behavior. A Mac clock change can
[stop a continuation early or permit a late round](timing/README.md#conditional-risks).
Both clients can accept an answer if the sender
[returns despite cancellation](timing/README.md#conditional-risks).
A delayed playback callback
could [clear a later Mac player](playback/README.md#playback-failure-and-callback-lifetime)
if its predecessor’s identifier was reused. Adjusting the Mac
wall clock could [change the displayed recording duration](hud/README.md#mac-recording-clock) before the timer fix.
On Windows,
a delayed capture worker can [open the microphone after cancellation](reopen/README.md#conditional-risks-at-the-stop-deadline).
A packet delayed beyond stop can [lose the tail without a warning](reopen/README.md#conditional-risks-at-the-stop-deadline).
A Mac microphone
callback arriving during startup could [restart a working graph](watchdog/README.md#first-buffer-ownership)
if no second buffer arrived before the first deadline. A refused Windows write
that leaves a byte prefix can [shift later audio](durability/README.md#conditional-risk-from-partial-writes).
An interrupted repeat
import can [hide an installed model](models/README.md#conditional-risk-during-an-interrupted-manifest-rewrite)
if only a prefix of its replacement manifest reaches disk. Two Mac launches could
[both defer](ownership/README.md#mac-ownership-during-simultaneous-launch)
if both processes became visible before either left. Both apps can
[retry a daily quota error](hints/README.md#conditional-risk-from-a-daily-quota-with-a-short-wait)
if a short delay accompanies it. The Mac can
[insert a prefix](#what-if-the-final-transcript-arrives-late) if Gemini
delivers completion before the last transcript. A restart can also
[change the formatting mode](startup/README.md#interruption-during-formatting-migration)
if only a prefix of preference writes survives. If a Windows input call
accepts only a prefix of its events, the typing adapter can
[repeat text or leave a modifier held](typing/README.md#conditional-risks-from-partial-acceptance).

## GitHub issue checks

The table below records the behavior checked on 2026-12-27. The linked
reproduction notes describe the original failures. The tests use scripted
services, synthetic recordings and isolated data folders.

| Issues | Behavior checked | Evidence |
| --- | --- | --- |
| #10, #6 | A queued row must still match its folder and qualify for retry. A change of service stops the current drain. A later drain for the new service can retry eligible legacy rows. | [Reconciliation](reconciliation/README.md), both RetryQueue suites |
| #11, #22 | A refused cancellation save revokes a separate recovery permission. An interrupted Mac rate-limit wait does not prepare a second upload. | Both CoordinatorVerification suites and [timing](timing/README.md) |
| #12, #13 | Windows retries locked settings for one second and blocks startup on a corrupt document or an unknown service. Late manual, queued and recovery results cannot change the next folder owner's files or index. | [Startup](startup/README.md) and [ownership](ownership/README.md) |
| #19, #20, #21 | Windows uses the half-second retry boundary, keeps audio when speech evidence contradicts an empty answer and requires a durable retry result before purging audio. | [Speech decisions](speech/README.md) and [retry durability](audio/README.md) |
| #23, #24, #8 | A missing Microsoft phrase or extra JSON value invalidates the response. Both clients include the nine documented batch regions. | [Buffered replies](replies/README.md) and [Microsoft vector](../shared/vectors/microsoft.json) |
| #14, #15, #16 | Windows samples clipboard revisions inside the read and write operations. A competing copy detected before replacement or key-down stops the paste. A refused write directs the user to History without a copy-success cue. | Both ClipboardVerification suites and [delivery](presentation/README.md) |
| #17, #18 | Windows stops when focus keeps moving or changes between typing batches, and avoids resending an accepted prefix. | [Typing](typing/README.md) and the foreground process cases in VerificationTests |
| #3 | Undo skips changed Dictionary entries and reports only the changes it made. | [Learning vector](../shared/vectors/learning.json) and both LearningVerification suites |
| #4, #5, #7 | Microsoft needs a valid resource name. Changing to a different valid name reopens authentication failures. A credential read failure does not prompt for a replacement key. A missing runtime offers a service switch. | [Preference checks](preferences/README.md), [headless](headless/README.md), TrayStatus and settings change tests |

These checks cannot establish behavior on a real Windows desktop or rule
out another app changing focus or clipboard contents between the final OS
check and key delivery. Cancellation recovery assumes at least one of the
metadata write and the independent permission update can succeed.

## Mac 0.4

The [issue list and acceptance criteria](../docs/design/macos-0.4/README.md)
connect 30 findings to their specs. The [scope map](SCOPE.md) distinguishes
finite traces, proofs, scripted application behavior and real-device checks.

| Area | Added evidence |
| --- | --- |
| [Service ownership](selection/README.md) | 33 Lean theorems, 960 competing saves, 4,632 correction traces and 144 service replies. The full command also checks [upload authorization](transcription/README.md#mac-implementation-checks) with Z3. |
| [Delivery](sleep/README.md) | Live and batch replies across sleep, wake or quit. Refused paste, field changes, concurrent clipboard writes, replacement folders and delayed Return. |
| [History](durability/README.md) | 112 process exits, two scans per cut and a launch drain. [Stale drafts, selections](deletion/README.md) and [cleanup](preferences/README.md) include refused writes. |
| [Local inference](watchdog/README.md#text-from-overlapping-decoder-windows) | Window receipts and generated speech at decoder boundaries, [model loading without downloads](runtime/README.md), [foreground priority](turn/README.md) and [speech detector deadlines](speech/README.md). |
| [Setup and controls](startup/README.md) | Startup ownership, permission changes and practice identities, plus [feedback while a shortcut is disabled](hud/README.md). |
| [Hints](screen/README.md) and [learning](evidence/README.md) | Structured and decorated labels before extraction, including serialized requests. Distinct visits to the same spelling in one insertion count once. |

## macOS priority fixes

These are targeted regression results in the working tree. A number of
the original findings span platforms. A passing Mac reproduction alone
does not close those across the repository.

| Area | Behavior checked after the fix |
| --- | --- |
| [Startup](startup/README.md) and [ownership](ownership/README.md) | Interrupted cleanup preserves the formatting choice. Concurrent launches claim one data folder before migration. |
| [Paste Last and Copy](repaste/README.md) | The optional shortcut and menu resolve the current delivery. A failed clipboard write tries to restore the previous items only while it owns the board. |
| [History](history/README.md) and [playback](playback/README.md) | The three Retry controls require a nonempty recording. Stop survives audio removal and playback failures appear inline. |
| [Screen hints](screen/README.md), [model downloads](downloads/README.md) and [runtime](runtime/README.md) | Title and field share one budget. Short replacement responses consume retries. A request retains its selected local model. |
| [Microphone](watchdog/README.md) and [late live input](lifecycle/README.md#the-remaining-live-ordering-risk) | A callback during startup belongs to the new graph. Gemini waits briefly for a late input transcript within the finish budget. |
| [Dictionary backups](portability/README.md) and [learning](evidence/README.md) | Backups retain term ownership and effective casing. One observation gives one spelling credit. Explicit refusals outlive the pending evidence cap. |
| [Lifecycle](lifecycle/README.md) | A later double-tap window ignores an old timer on the same press. Failed paste posts cannot replace a newer paste. Repeated wakes preserve History-only routing. |
| [Request budgets](timing/README.md) and [hints](hints/README.md) | An expired wake cannot start an inline resend. Gemini uses monotonic elapsed time, checks cancellation around every continuation and stops on unsupported media or a daily quota. |
| [Sleep](sleep/README.md) | Capture interrupted by sleep queues for History. The 24 sleep cases issue no batch request before wake and never paste or submit. The 24 ordinary releases still follow the normal insertion rules. |
| [Hotkeys](#hotkeys-and-unexpected-recording) and [Stop](hud/README.md) | Elapsed time, a changed binding and a disabled lock invalidate a pending double tap. Stop remains available during headset startup and coaching. The offscreen probe checks 145 display transitions. |
| [Processing, timing and Undo](hud/README.md#mac-processing-and-controls) | Live previews and corrections preserve “Still working…”. The recording timer, cancel cue and correction hold ignore wall-clock changes. Undo labels match all 100 batches, including repeated entries. |
| [Missing words](hud/README.md#mac-warning-order) | Distinct warnings wait in arrival order ahead of learning and background notices. Both idle preferences pass the 499-edge SwiftUI replay. |
| [Retention](preferences/README.md) and [migration](startup/README.md) | Delayed cleanup respects newer settings in 60 schedules. All eight folder migrations keep their audio, including a failed move followed by relaunch. |
| [Capture](mixing/README.md) and [gaps](capture/README.md) | The writer flushes buffered samples at stop. All nine 400 ms clips reach the recognizer. Negative floating-point zero counts as silence. Losing the first buffer now warns and suppresses automatic Return. |
| [Speech decisions](speech/README.md) | A second chance begins at 8,000 frames. Detected speech and rejected language responses survive a quiet peak. The 44 end-to-end cases include genuine silence controls. |
| [Encoding](encoding/README.md) | All 96 FLAC ranges decode sample for sample, including sub-block lengths. Four interrupted recordings reach the test endpoint with audio. |
| [Text](text/README.md), [Microsoft replies](replies/README.md) and [Gemini](hints/README.md) | Removing a final credit preserves leading signs. Malformed phrases fail the whole reply. Gemini validates all parts against the initial language selection. |
| [Retry](audio/README.md) and [editing](deletion/README.md) | Retry cannot claim success or purge on a refused metadata write. A saved edit retains precedence even after reverting its wording. Deletion suppresses stale retry feedback. |
| [History correction](deletion/README.md#mac-history-correction-after-a-refused-write) | A refused save leaves the draft open. Only a successful save replaces displayed text and starts learning. The store and next edit agree after reindexing. |
| [Mac delivery and relaunch](durability/README.md#mac-delivery-and-relaunch) | A correction after a refused first write keeps the partial marker with the raw transcript. With “Never keep audio” selected, incomplete transcripts keep their recordings through insertion and recovery. |

The tests use temporary stores, scripted input and intercepted requests.
They do not measure actual device timing, service behavior or the
frequency of these failures in use.

## Hotkeys and unexpected recording

The table preserves the original findings. See [current Mac timer ownership](lifecycle/README.md#hotkeys-suspension-and-clipboard)
for the interval and same-press fixes.

The [Swift checks](../macos/JotCore/Tests/JotCoreTests/HotkeyVerificationTests.swift)
and [Windows Core checks](../windows/tests/WhisperJot.Core.Tests/Hotkey/HotkeyVerificationTests.cs)
drive the production routers with virtual timestamps. The recording probes
deliver their intents to real coordinators with fake microphone hardware.
No keyboard hook is installed and no real sound is recorded.

| Schedule | Observation |
| --- | --- |
| Enable double-tap. Press at 0 ms, release at 125 ms and let the 500 ms interval expire without delivering its callback. Press again at 750 ms and release at 1,500 ms. | The second press locks hands-free. Both coordinators are still recording after both releases. This reproduced for every Mac key and all seven classified Windows bindings. |
| Choose Ctrl+Space or Alt+Space on Windows. Hold Space first, add the modifier at 200 ms, then deliver a repeated Space down at 700 ms. | The initial Space passes through. The repeat starts the simulated microphone and the release is swallowed. Both left and right modifiers reproduced it. |
| On Windows hold a single-key binding and then Space or Escape. Miss the modifier release while the gesture is still held. Reinstall and resync, then repeat and release the gesture. | The initial gesture is consumed but its repeat and release pass through in all eight cases. The Mac router retained ownership in the eight equivalent cases. |

Both processors used pending state to recognize a second tap. Neither checked
the elapsed interval again on the second down. The [Mac timer](../macos/JotCore/Sources/HotkeyEngine/EventTapEngine.swift)
is armed on a separate queue. The [Windows timer](../windows/src/WhisperJot.Platform.Windows/KeyboardHook.cs)
posts a command to the hook thread. These tests hold back callback delivery
to check the ordering, without measuring the incidence of such delays.

The [Windows keyboard](../windows/src/WhisperJot.Core/Hotkey/HotkeyKeyboard.cs)
classifies combo triggers before the [router](../windows/src/WhisperJot.Core/Hotkey/HotkeyRouter.cs)
checks for ordinary autorepeat. During recovery the router clears its down-key
set after a missed binding release. The next repeat takes the fresh-key path
and clears the swallowed-key record. The tests assume a repeated down is
delivered in these sequences. Actual keyboard firmware, layout and Windows
event delivery remain outside the check.

Reproduce the native key checks from the repository root with

```bash
export JOT_HOTKEY_CASES="$(mktemp)"
python3 verification/hotkeys.py --mac > "$JOT_HOTKEY_CASES"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter HotkeyVerificationTests
python3 verification/hotkeys.py > "$JOT_HOTKEY_CASES"
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*HotkeyVerificationTests' --minimum-expected-tests 6)
rm -f "$JOT_HOTKEY_CASES"
```

## Dictionary edits and Undo

The [Swift](../macos/JotCore/Sources/Learning/EditLearningCoordinator.swift)
and [Windows](../windows/src/WhisperJot.Core/Learning/EditLearningCoordinator.cs)
coordinators remember the entry ID and which fields a learning notice
changed. When an entry already existed, Undo resets those fields without
checking whether the user has since changed them.

1. Start with a manual or imported entry for `Kubernetes` with casing off.
2. Fix “cooper netties” to “Kubernetes” in History. Keep the resulting
   learning notice available.
3. In the Dictionary replace the learned spelling with `KubeAlias`.
4. Undo the earlier learning notice. The entry and star survive, but the
   manually entered spelling disappears. The replacement engine now leaves
   `KubeAlias` unchanged on the next dictation.

The same issue occurs if learning turns casing on and the user explicitly
turns it off and back on. Undo switches it off. Both cores reproduced
the issue for each of eight combinations of existing entry origin and
learning order (spelling, casing, spelling then casing, or the reverse).
The eight controls with no later edit reverted the learned fields correctly.
The tests verify the saved entry before Undo and the replacement behavior
after it. They invoke the coordinators directly, without measuring how long
the notice remains accessible in each UI.

### Equivalent spellings on Windows

The Windows [Dictionary](../windows/src/WhisperJot.Core/Settings/DictionaryStore.cs)
uses ordinal case-insensitive comparison. The [learning store](../windows/src/WhisperJot.Core/Learning/LearningStore.cs)
compares lowercased strings. Neither collapses canonical equivalents.
The [Unicode normalization forms](https://learn.microsoft.com/en-us/dotnet/api/system.text.normalizationform)
allow a single visible letter to have multiple representations. For
example, the last letter of “Café” can be one precomposed character or
an e followed by a combining acute accent.

The tests use Café, Åland, Jalapeño, آباد and 한글 in composed and
decomposed form, in both storage directions. Windows accepted duplicate
entries and explicit corrections of declined terms in all ten cases.
Allowing the alternate form left the original declined. Swift kept each
pair together. For Café the tests also run the History fix through the
real learner. Windows relearned the alternate form in both directions.
The controls confirm each form can be learned when allowed.

Reproduce the learning checks from the root with

```bash
export JOT_LEARNING_CASES="$(python3 verification/learning.py)"
export JOT_NOTICE_CASES="$(python3 verification/learning.py notices)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter LearningVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*LearningVerificationTests' --minimum-expected-tests 5)
```

## Clipboard races

The table below records the original observations. The [Mac clipboard
proofs and replays](lifecycle/README.md#hotkeys-suspension-and-clipboard)
also cover failed posts during a newer paste.

The [Mac tests](../macos/JotCore/Tests/JotCoreTests/ClipboardVerificationTests.swift)
use the production pasteboard adapter on a private AppKit pasteboard. The
[Windows Core tests](../windows/tests/WhisperJot.Core.Tests/Insertion/ClipboardVerificationTests.cs)
use a simulated clipboard, keyboard and clock. Neither sends a system
keystroke. The key-down observation identifies what a paste could read at
that moment. It does not show what a particular receiving app consumed.

| Schedule | Observation |
| --- | --- |
| Both platforms read the original clipboard. The user copies something new. The app writes the transcript, posts the key and restores. | The original comes back, replacing the user's newer copy. Checking ownership at restore cannot recover content that was never in the snapshot. |
| Both platforms write the transcript. The user copies something new before the app samples the revision and posts the key. | The key-down probe sees the user's new copy. In Mac promise mode, the wait also expires without a read of the original promise. The transcript replaces the user copy, and a forced restore brings back the old snapshot. |
| On Windows, A's timer fires. The first open for restoration is busy. B starts during the retry interval. | A's snapshot has already left the pending slot. B cancels the retry, reads A's marked text, and saves an empty snapshot. The keys see A and B in order, then B restores an empty clipboard. |

The first two findings concern the period **before posting**. A copy made
just before the restore operation passed the separate ownership checks.
[OpenClipboard](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-openclipboard)
excludes writers for one open. The [Windows adapter](../windows/src/WhisperJot.Platform.Windows/Win32Clipboard.cs)
reads and writes in separate opens. Its retry uses a cancellable 10 ms gap.
The [Mac adapter](../macos/JotCore/Sources/InsertionEngine/PasteInserter.swift)
also reads and writes separately. AppKit's
[change count](https://developer.apple.com/documentation/appkit/nspasteboard/changecount)
tracks ownership changes. The model leaves out the smaller race between
the last change-count check and clearing the pasteboard.

To reproduce the native clipboard cases alone from the repository root, run

```bash
export JOT_CLIPBOARD_CASES="$(python3 verification/clipboard.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter ClipboardVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*ClipboardVerificationTests' --minimum-expected-tests 5)
```

## What if the final transcript arrives late?

The [Gemini live transcription guide](https://aistudio.google.com/docs/live-api/live-transcribe)
uses either completion flag to advance to the next turn. The
[general Live API reference](https://aistudio.google.com/api-reference/live#BidiGenerateContentServerContent)
does not guarantee ordering of input transcripts relative to other messages.
Checked 2026-12-30. We have no live trace establishing whether the
transcription-only model ever sends the following sequence.

1. The client sends all the audio and successfully flushes the end message.
2. The scripted server sends the first finalized segment followed by
   `turnComplete` or `generationComplete`. It schedules the last transcript
   update 250 ms later, well within the eight-second finish budget.
3. [LiveTranscriptionSession](../macos/JotCore/Sources/TranscriptionClient/Live/LiveTranscriptionSession.swift)
   originally accepted the turn and closed the socket. All byte counts matched.
4. Both SMART and VERBATIM inserted and saved “first” instead of “first last”.
   The scripted transport reports a closed input stream for the second
   update. The batch service receives zero requests. The temporary recording
   still holds every sample under the test's retention setup.

The [bounded wait](lifecycle/README.md#the-remaining-live-ordering-risk) now
covers those 250 ms arrivals inside the finish deadline. Reproduce the eight schedules, including combined first-segment and completion frames, with

```bash
JOT_VERIFY=1 ./macos/scripts/test.sh --filter LiveVerificationTests/testCompletionBeforeTheLastInputTranscript
```

This is a conditional counterexample. A stronger ordering guarantee specific
to the transcription model would exclude the schedule. The proof below
makes that assumption explicit. A fixed delay alone would leave later
arrivals outside the check.

## Cancellation followed by recovery

The [Swift coordinator](../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
and [C# coordinator](../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs)
both publish the cancelled state even if saving `cancel_pending` fails.

1. Begin a recording with a matching service selected. Leave audio on disk.
2. Refuse the metadata replacement and cancel. The coordinator acknowledges
   cancellation. The last readable status is still `recording`.
3. Simulate process exit before stop completes. Alternatively let stop finish
   with its final metadata write refused as well.
4. On restart, the scanner treats the file as an interrupted recording.
   The newest eligible item causes one automatic transcription request.

Each core tested cancellation while recording or finalizing, independent
success or failure of the initial and final writes, and snapshots before
and after stop. Six of 16 observations per core made a request. The
before-stop snapshots repeat across the two future final-write choices.
A successful marker prevented every automatic retry in this matrix.
When only the marker failed, a successful final save prevented the later
restart from sending the recording.

The tests use 12 seconds of synthetic input, a temporary folder, the real
coordinator, metadata writer, index and recovery scanner, and a scripted
service. Swift makes the temporary folder read-only. Windows Core gets a
directory at the temporary file path. Recovery receives the saved metadata
with a different run ID to simulate relaunch. The tests exercise failed
replacements, without simulating physical disk loss or killing the process.
Run the Mac check as a regular user so file permissions apply.

```bash
JOT_VERIFY=1 ./macos/scripts/test.sh --filter CoordinatorVerificationTests/testRestartAfterRefusedCancelMarker
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit only \
  --filter-method '*Restart_after_refused_cancel_marker' --minimum-expected-tests 1)
```

The persisted state after a refused save can be identical to a genuine
interruption. A change to recovery must account for both histories. Keep
the recording available for manual recovery when intent is uncertain.

## Reproduce the Windows finding

From `windows/` with the .NET 10 SDK on any supported development host, run

```bash
dotnet test --project tests/WhisperJot.Core.Tests --explicit only \
  --filter-method '*Only_the_inspected_process_receives_input' --minimum-expected-tests 1
```

[RunLadderAsync](../windows/src/WhisperJot.Core/Insertion/InsertionCoordinator.cs)
deliberately caps retargeting at three changes. The property checked here is
that input requires a positive focus verdict for the last observed foreground
process. Otherwise the app can type into a field whose eligibility is unknown.

1. Process 42 has focus. While its inspection completes, 43 comes to the front.
2. Repeat through 44 and 45. Each inspected process answers `InTarget`.
3. While inspecting 45, switch to 46. The coordinator reads 46, reaches the
   retarget limit and proceeds using the verdict for 45.
4. Short text goes to keyboard output. Multiline text takes the paste path.
   Neither path asks for 46's verdict.

The [reproduction](../windows/tests/WhisperJot.Core.Tests/VerificationTests.cs)
runs 0–4 switches × 3 final verdicts × 2 text shapes. Six of 30 schedules
violate the property. The scripted verdict for 46 is never consumed, including
when it is `SecureField`. The test observes calls to the output interfaces.
It does not establish which window receives a real OS event. No input is sent
to a real window. A conservative resolution would keep the transcript in
History if the last observed destination is still unchecked at the limit.

## What the checks establish

[check.py](check.py) explores reachable states breadth first, so a failed
edge has a shortest trace from the initial state. The [negative controls](test_check.py)
break properties in memory and require counterexamples. Run
`python3 verification/check.py` for the finite models alone. That command cannot
establish agreement with a changed Swift or C# implementation.

The full command checks Swift against the [shared vectors](../shared/vectors/)
and replays the corresponding relations in C#. The independent properties
still apply after vector regeneration. The session and pending-set graphs
are small enough to visit every edge without imposing a maximum trace length.

| Relation | Claim and limits |
| --- | --- |
| [Mac lifecycle](lifecycle/README.md) | 84 Lean theorems and 2,948 concrete examples cover timer ownership, repeated sleep and wake, clipboard restoration, hint fallback, continuation budgets and live finalization. The weaker server ordering still admits a prefix. |
| [Mac reliability](reliability/README.md) | 130 Lean theorems cover interruption recovery, routing, retry budgets and edits, audio retention, packet ordering, insertion, learning, Undo and History feedback. The kernel checks 3,297 concrete examples. |
| [Mac dictation](dictation/README.md) | 59 Lean theorems cover Dictionary priority and vocabulary limits, live and batch decisions, second attempts, recording retention, per-session submission, menu controls and persistent key problems. Native replays include all 28 session states, all 14 failure reasons and the Dictionary editor. |
| [Session](session/README.md) | Fifteen Lean theorems cover the session reducer and its connection to the recording pill. All 28 named states are reachable. Across 43 events per state, only a new begin restarts a terminal session. Cancellation through transcription prevents late completion from reviving that session. Recording failure goes through finalization. Insertion requires a ready transcript. Secure blocking has a distinct terminal result. Accepted events strictly increase rank within a session. Ignored events can repeat forever. |
| [Windows microphone recovery](reopen/README.md#model-and-symbolic-checks) | A model checks 1,052 callback and command orders. Ten Z3 checks cover retry budgets, notification ordering, stalling and channel closure. |
| [Recording display and controls](hud/README.md#evidence-and-bounds) | A 29-state model checks 145 Mac transitions. Twenty-nine symbolic checks cover processing, timing, placement, smoothing and Undo. A separate [105-state warning model](hud/README.md#mac-warning-order) checks 499 edges with six symbolic obligations for accounting and progress. [Nine Lean theorems](hud/README.md#lean-proofs) cover Stop, slow feedback and warning order. Lean checks both models against the definitions used in the proofs. |
| [Live settings](preferences/README.md#formal-evidence-and-limits) | The settings model follows three updates through 1,136 states and 2,332 edges. Sixteen symbolic checks cover notification order, switch replay, tap eligibility and retention. |
| [Microphone restarts](watchdog/README.md#bounds-on-restarts) | A 72-state model checks timeout and route-change sequences. Nine symbolic checks cover timer ownership and a 24-start bound when a buffer is credited to its own graph. |
| [Mixing and sample timing](mixing/README.md#formal-scope-and-controls) | Z3 checks 21 properties of sample positions, gain, cancellation, signed zero, restart limits, a rational sample clock, the 400 ms threshold and dropout markers. |
| [Capture queue](capture/README.md#what-was-verified) | A seven-packet model explores 685 Mac and 9,931 Windows states. Ten Z3 checks cover accounting, frame order, forwarding after successful writes and gap classification. The proofs assume a serial writer, whole writes or total refusals and a synchronous accepting sink. |
| [Speech decisions](speech/README.md#what-the-checks-establish) | Sixteen Z3 checks cover the batch gates, retries, terminal outcomes and noise-floor rank. They use frame counts and predicates on computed energy. Actual model predictions and floating-point computations are outside the proof. |
| [Headless startup and dispatch](headless/README.md) | All 160 readiness configurations and 12 orders of startup completion, quit, key press and release. A separate two-producer model checks orderly shutdown across 3,208 dispatcher states. |
| [Sleep and lock](sleep/README.md#model-and-limits) | The Windows state graph covers 204 states and 364 edges for a single dictation and one absence. Mac decisions use the compiled sleep task with simulated delivery. |
| [History and Dictionary lists](history/README.md#list-correspondence) | Z3 checks 22 obligations for row moves, synchronization, refresh generations and History eligibility. The list argument assumes stable, unique IDs and a fixed target. |
| [Notices](presentation/README.md#formal-scope-and-controls) | The single-slot notice graph covers 55 states and 292 edges, starting with a terminal result and at most one missing-words warning. Eight copy cases compare the reported outcome with the simulated board. |
| [Windows input](typing/README.md#symbolic-and-native-checks) | Z3 checks 21 arithmetic obligations covering UTF-16 boundaries, progress, event counts, prefix accounting, paste fallback and focus changes. The partial-delivery model assumes accepted events form a prefix. |
| [Transcript transformations](text/README.md#what-the-proof-covers) | Fifteen symbolic obligations check alignment and traceback, token coverage, credit trimming, numeric containment, negation and the 24-hour cleanup window under the stated assumptions. |
| [Model downloads](downloads/README.md#what-the-checks-establish) | Two-attempt progress graphs cover 100 Mac and 81 Windows states. Sixteen symbolic checks cover ranges, file length, publication and the termination bound when successes advance and failures preserve the partial. |
| [Runtime lifecycle](runtime/README.md#state-models-and-implementation-checks) | A 24-state Windows gate and timer model checks active and idle ownership. A second 21-state graph compares the model used for decoding with the one recorded at completion. |
| [Audio encoding](encoding/README.md#evidence-and-bounds) | Z3 checks 48 obligations for predictor arithmetic, residual coding and partition coverage, quiet cuts, request budgets and model-dependent format selection. |
| [Deadlines and cancellation](timing/README.md#evidence-and-bounds) | Seventeen symbolic checks cover request and profile budgets, clock changes, cooperative cancellation and the first result of racing tasks. A model enumerates 748 event orders after an interrupted wait. |
| [Buffered reply handling](replies/README.md#evidence-and-bounds) | The response model compares 1,458 retry sequences. Fourteen symbolic checks cover phrase accounting, message consumption, retry outcomes and budgets. |
| [Gemini continuations](continuation/README.md#evidence-and-bounds) | Fourteen symbolic checks cover the round limit, prefix retention, cancellation, completion status, fragment offsets and the time available for one resend. |
| [Nested retries](hints/README.md#request-bound) | Nineteen symbolic checks cover the 180-attempt bound for one Gemini segment, distinct hint profiles, suppression and selected language subsets. |
| [Screen hints](screen/README.md#symbolic-checks-and-limits) | Nineteen symbolic checks cover ranges, ranking, chunk progress, term and byte limits and callback ownership. The schedule model covers 80 orders of three readers across two cancellations and one upload. |
| [CSV and import limits](portability/README.md#evidence-and-bounds) | Fourteen symbolic checks cover quoted field boundaries, first occurrences, import progress, explicit casing and spelling-rule eligibility. |
| [Playback ownership](playback/README.md#formal-evidence-and-limits) | A 76-state model checks 408 History playback transitions. Sixteen symbolic checks address callback identity, control visibility, stale actions and revision ordering. |
| [History reconciliation](reconciliation/README.md#formal-evidence-and-limits) | A 180-state model explores 381 transitions involving two IDs and pending requests. Eighteen symbolic checks cover folder ownership, automatic dispatch, retry budgets and retention. |
| [Competing History operations](deletion/README.md#interruption-and-proof-bounds) | Thirteen symbolic checks cover folder ownership, edits during Retry, purge and conflict handling. The Windows writer model covers five transaction orders and 30 restart cuts. |
| [Launch and ownership](ownership/README.md#lock-evidence-and-bounds) | Ten symbolic checks cover admission, write authority and link ordering. The Mac launch model checks 1,701 schedules for up to three copies. |
| [Model files](models/README.md#what-was-checked) | Seventeen symbolic checks cover copy and header arithmetic, publication, selection and label length. A separate model compares all ten interleavings of a duplicate import and removal with the compiled implementation. |
| [Last transcript and search](repaste/README.md#evidence-and-bounds) | Twelve symbolic checks cover cache timing, manual submission, delivery guards, stale query publication and literal LIKE escaping. |
| [Learning limits](evidence/README.md#evidence-and-bounds) | Fifteen symbolic checks cover expiry, eviction, repeated observations, refusal retention and persistence of a reset. |
| [Recording durability](durability/README.md#formal-scope-and-controls) | Eleven symbolic checks cover frame deficits, partial appends, byte alignment and short reads. Eleven more cover correction precedence, retention across process exits and recovery routing on Mac. |
| Retry signals | All 16 sets of pending signals and 79 enqueue/take edges. Repeated signals coalesce. Every take consumes the highest-priority pending signal. No scheduling fairness or concurrent storage guarantee follows. |
| Recovery and retention | All eight Boolean triage inputs. Seven row shapes × three ages × three policies × two deletion paths × two recency values. Stored words take priority, manual retry audio survives, and immediate removal spares partial transcripts. This composes pure decisions. It does not assert that every row is scanned on launch. |
| Failure routing | Twelve service error classes plus two local retry errors, each tested online and offline. Check retry dispositions, terminal failure classification, and the four trigger allowlists. Actual error payloads use the shared fixtures. |
| [Long recordings](audio/README.md#symbolic-checks) | Z3 checks 22 obligations over sample ranges, recovery work, gap flags, retry selection and reindexing. The exact coverage argument allows arbitrary input lengths and positive windows. The separate machine arithmetic bounds assume a ten-minute clip at 16 kHz. |

### Hotkey routing

[hotkeys.py](hotkeys.py) checks a finite reference grammar and generates a
shortest input prefix to each state followed by each available event. A
state records the grammar phase, binding edge, double-tap setting, external
Escape ownership, and whether Space, Escape and one ordinary key are up,
passed or swallowed. Elapsed hold time has three regions, below 300 ms,
300 ms to just below one second, and at least one second. The pending
second-tap window assumes the timer arrives on time. Press IDs are reduced
to current, stale or external. Counter rollover is excluded.

Across 1,152 states and 19,072 edges the model checks press ownership,
repeat and release consumption, accidental chords, Escape availability and
timer effects. The Mac model additionally remembers a lock setting
invalidated during a pending tap, covering 1,224 states and 20,300 edges.
Swift replays 40,600 traces and C# replays 66,752, checking
every intermediate observation. Timing-free Space applies to fn and
already-classified Windows combos. The other bindings use the modifier delay.
The Mac consumes binding edges while the Windows router passes them on.
The tests also sample 0, 299, 300, 301, 999, 1,000 and 1,001 ms directly.

The trace rows contain a timing mode, input sequence and six characters
per observation. They encode intent, consumption, timer action, grammar
phase, binding position and press number. In the input, `d/u` change the
binding, `s/e/a` press Space, Escape or an ordinary key, `c` presses chorded
Space, and `S/E/A` release those keys. Repeated downs are echoes. `t/x`
toggle double-tap and external cancellation. `z/r` end or reset the current
press and `Z/R` deliver stale notices. `f/g` reapply the binding or repair
a missed release. `h/l` advance hold time and `w` delivers the pending timer.

The ordinary graph repairs missed releases only with the other keys up.
Three separate model checks cover the failing schedules above. The Windows
physical keyboard test also enumerates 1,440 ordinary sequences, comprising
all 90 down/up orders for a modifier, a trigger and an extra modifier over
16 left/right binding combinations. It checks intent, active state, key
consumption and Alt menu masking. The graph starts after key classification
and does not prove correctness of platform input delivery.

### Concurrent reconnect

[reconnect.py](reconnect.py) models the Windows queue separately. An offline
request has already sampled generation zero. An older drain owns the gate and
is about to check for more work. One recording becomes visible and one
reconnect arrives. Every interleaving in the model must send that recording
exactly once and end with recovered words.

The actions split the generation increment, trigger publication, History
visibility, generation comparison, late arrival, worker scheduling, gate
entry, pending reads, signal consumption, query, request, completion, release
and post-release recheck. With a single signal bit, taking a trigger uses the
successful atomic update or the observation of an empty mask. Workers in the
same phase are interchangeable. The graph is acyclic and has one successful
leaf across 1,133 states and 2,768 edges.

This is a hand abstraction of [RetryQueue](../windows/src/WhisperJot.Core/History/RetryQueue.cs).
It assumes a usable link after reconnect, a matching service, working storage,
one eligible row, serialized visibility of the index write and query, a
successful response, and no cancellation, disposal, quota wall or other row.
It covers completed steps, excluding a worker or network call that never
returns. Removing the late-arrival path or the recheck strands a row.
The native waiting-recording tests exercise selected schedules. A source
change requires reviewing the correspondence with this model.

### Learning evidence and notice merging

The [capacity and persistence checks](evidence/README.md) extend the
two-key model below to eviction and refused file operations.

[learning.py](learning.py) generates two tables for the [Swift](../macos/JotCore/Tests/JotCoreTests/LearningVerificationTests.swift)
and [C#](../windows/tests/WhisperJot.Core.Tests/Learning/LearningVerificationTests.cs)
tests. The native suites check each output, including intermediate steps.

- **Evidence.** Fifteen reachable states, with ten actions per state. The
  alphabet includes spelling sightings with two casings of the wrong form
  and two of the right form, casing correction, explicit acceptance,
  decline, allow, reset, and advancing 30 or 31 days. The two evidence
  keys share a declined term. Age saturates beyond 30 days. Expiration
  runs on the next nonempty observation. Each edge is replayed from a
  shortest prefix. Both stores are reopened after each step. On Mac this
  uses a fresh preferences instance in the same suite, not a process restart.
  Windows uses temporary files and an injected clock. These checks cover
  the evidence layer after correction classification. Windows can require a
  second History fix for an ordinary word when no lexicon is present.
- **Merge.** Two distinct IDs, each absent, newly added, or updated in
  spelling, casing or both. Include both entry orders. These 41 notices
  yield 1,681 pairs checked against both implementations and 68,921 triples
  checked for associativity in the model. The first occurrence determines
  position, the last supplies the current payload, and an addition anywhere
  in the group takes precedence over field-only Undo. The model assumes
  one occurrence per ID within a notice. A separate model interleaves later
  user edits with one open notice and finds the two stale Undo traces.
- **Mac readback.** A synthetic reader holds the timed check open while
  a second check starts. All 16 pairs of unchanged, spelling-only,
  casing-only and combined edits credit the same correction at most once.
  The range checks cover 575 combinations of context length, Unicode
  symbols and trailing returns, each with matching and altered context.
  They test the production matching and diff functions without reading
  any real window.

### Clipboard ownership

[clipboard.py](clipboard.py) checks sequences of arbitrary length over a
finite alphabet. The serial model treats each successful paste as a
completed key post with a deferred restore. The observer separately
remembers the last durable copy. At every reachable state, a restore
must yield that copy. Revision equality is abstracted to one ownership
bit, assuming no sequence wrap or reuse. A later automatic paste filters
a Mac copy-only fallback because the app marks it transient.

The verification script generates a shortest path to each source state,
takes each outgoing edge and appends a final restore. It passes those
synthetic traces to both native suites as `JOT_CLIPBOARD_CASES`. Each
implementation checks content and session marker after every step. These
are bounded implementation replays, with no claim that hidden native
state is fully characterized by the model.

| Symbol | Operation |
| --- | --- |
| A, B | Automatically paste one of two transcripts |
| X, Y, a, - | User copy, including an unmarked copy of the exact text A, or clear |
| K, R | Copy only, or force the pending restore |
| F, G | Windows refuses a paste write or a copy-only write before changing the board |
| 1, 2 | Finish posting A or B in the Mac overlap schedules |

The serial check covers 29 Mac states and 232 edges, and 35 Windows
states and 350 edges. Swift replays every edge with and without a
promised read. The separate Mac overlap check places one copy, copy-only
or restore in each gap of the three post/return orders, plus the orders
with no extra action. The 48 schedules run under four read-mode pairs.
One more check covers 64 pairs of marker sets on a private Mac board,
including concealed and transient items. Windows checks 16 combinations
of format subsets and session-marker presence at the Core boundary.

The three failing interleaving checks split the serial steps at the
boundaries listed above. They model one independent copy or one blocked
restore retry. They do not model sequence wrap, real recipient reads,
partially successful native writes, or platform-specific object formats.
### Live audio and completion

[live.py](live.py) splits the streaming protocol into three checks. These are
hand abstractions of the Swift code. The byte counts and flags connect the
checks, with no claim about operating-system packet delivery or server behavior.

- **Send order.** Across 214 states and 343 edges, a serial producer writes
  one to three labeled equal-size packets, offers each to a two-packet ring,
  and posts a wakeup. Pump startup can overlap this work. Stop joins the
  producer before posting the end. Every reachable end has delivered all
  non-evicted packets in order. Each written packet is accounted for once,
  even on failure. The finite graph is acyclic and has no stuck sender.
  A failed send stops the pump. The model
  starts at successful file writes and treats the ring drain as atomic.
- **Reply order.** Across 44 states and 88 edges, two authoritative updates,
  previews, early completion, errors and the end-send continuation race.
  Once end sending starts, the ordered model allows completion only after
  both authoritative updates. Promotion also requires a successful flush.
  Set `ordered=False` in the receiver to remove the server assumption.
  The negative control requires the checker to find a prefix promotion.
- **Finish policy.** The 1,152 combinations cross setup, end flush, turn
  completion, failure, expiry, eviction and cancellation with under/equal/over
  byte counts and absent, nonempty or explicitly cleared final text.
  This checks the abstract decision table. Several input combinations
  intentionally represent inconsistent observations. Native tests exercise
  selected combinations with real code.

The [native live checks](../macos/JotCore/Tests/JotCoreTests/LiveVerificationTests.swift)
use a scripted transport with the real Gemini, Microsoft and Grok dialects.
The [Microsoft streaming guide](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming-realtime)
and [Grok speech-to-text guide](https://docs.grok.com/developers/model-capabilities/audio/speech-to-text)
describe the commit and final-message formats used here. The fake transport
forces a final reply to be processed before an end send throws. That reply
must still be rejected. Every full dictation uses the real capture engine
with a scripted microphone, a temporary History store, a scripted batch
endpoint and an insertion spy. No vendor connection or OS typing occurs.

### Two sessions sharing a coordinator

[handoff.py](handoff.py) begins after Esc during capture or finalization of
A, with a durable pending marker. A's stop may have both a finalization
waiter and a cancellation waiter. They can resume in either order after
the stop result becomes available. B can start before or after either one.
The model uses the shared transition table for B, including early release,
locking, quitting before upload, and the four insertion outcomes. At most
one correction and one deletion can occur during insertion.

The reachable graph is acyclic with 337 states and 712 edges. Across 34
terminal outcome classes, A's cleanup leaves B attached, B only accepts
its own stop result, a saved correction survives the insertion outcome,
and deletion clears the paste-last buffer. Quitting during capture or
finalization leaves a recorded file for recovery without starting an upload.
In-memory mutations of each of these five safeguards produce short witnesses.

The unit of scheduling is a synchronous owner-thread action. The abstraction
assumes working storage, distinct session IDs and capture objects, nonempty
audio for B, no reentrant observers, and a completed transcription unless
quitting. It serializes History operations and assumes stop returns. It
does not cover a third session, cancellation of B, concurrent filesystem
operations, or the failed writes in the cancellation finding above.

### Bounded checks on the implementations

| Area | Exhaustive domain for this check |
| --- | --- |
| Two sessions | [Swift](../macos/JotCore/Tests/JotCoreTests/CoordinatorVerificationTests.swift) and [C#](../windows/tests/WhisperJot.Core.Tests/Session/CoordinatorVerificationTests.cs) exercise a release before cancel or cancel alone × 9 or 10 seconds × partial or complete text × four History actions × four insertion outcomes. Swift begins B before yielding to A's callbacks and checks the index again after reindexing. Windows runs each combination with A's callback arriving while B is warming, recording, finalizing, transcribing or done. That gives 128 Mac and 640 Windows cases. |
| Quit and relaunch | Eight cases per core vary release before A's cancellation, release before quitting B, and service selection on relaunch. Both files survive, A remains cancelled, and two consecutive recovery scans send only B once with a matching service or neither recording after a switch. |
| Capture handoff | Each core checks all 21,952 old/new/live state triples, both pending-lock values for each state, and listening indicators in the default presentation context. A delayed notice must leave a new capture alone. |
| [Mac startup and warm engines](watchdog/README.md#binding-the-decisions-to-swift) | Swift checks 1,920 first-buffer decisions, 225 warm graph decisions, 504 configuration changes and three timed recordings. A portable Swift probe schedules 823,543 sequences of spare engine requests, device changes, authorization, builds, publication and use. |
| [Windows device loop](reopen/README.md#recovery-and-lifetime-checks) | The managed loop checks 21,845 recovery paths, 36 interrupted waits, 21 tail drains, 12 startup event orders and seven deadline cases. The probe also tests cancellation, start failure and 33 resource lifetimes. |
| [Microphone packets](mixing/README.md) | Mac checks 4,752 mixer configurations, 4,374 repeat sequences, signed zero, 72 converter runs and nine dictations at the duration boundary. The Windows probe checks 256 flag combinations and 16 complete warning scenarios. |
| [Capture failures](capture/README.md) | 32 Mac dictations exercise conversion failures through the Return callback. A portable Windows probe checks 64 write patterns, ten warning cases for refused writes and 55 restart schedules against both the marker and the final notice. |
| [Speech and silence](speech/README.md#implementation-checks) | Each core checks 44 recording scenarios, 3,204 second-chance decisions and 1,024 binary level sequences plus a 1,201-reading stream. Mac checks 360 scan scripts around the detector threshold. |
| [Windows command line](headless/README.md#dispatch-and-command-coverage) | The portable probe replays startup and quit, 96 dispatch schedules, 382 invalid argument lists, synthetic setup input, folder contention and local commands. Core checks 7,774 ordered model selections. |
| [Sleep and insertion](sleep/README.md) | 24 Mac sleep cases and 24 ordinary release controls check saved samples, live and batch replies, History and Return. Windows checks 132 message combinations and 504 dictations across all seven bindings. |
| [History and Dictionary actions](history/README.md#bindings-and-limits) | Each core checks 26 Retry decisions after retention and 32 automatic drains. The Windows tests cover 1,317,161 list updates, 48 overlapping read schedules and action lookup after row changes. |
| [Recording controls and timers](hud/README.md) | Offscreen SwiftUI checks include 32 listening layouts, 48 cancelled callbacks, nine cancel cue cases, 72 correction schedules and 100 Undo batches. The Windows window code checks 19,200 elapsed times, 16 level gaps and 16 tap schedules. Placement covers 432 Mac and 180 Windows configurations. |
| [Preferences](preferences/README.md) | Both apps check 60 sweep schedules. Mac checks 4,096 switch combinations, 256 idle limits and 32 tap cases. Windows checks 4,608 display combinations, 98 individual edits, 98 tap cases, 40 notification schedules, four worker interleavings, 12 deferred edits, eight startup results and 72 Advanced forms plus six failed saves. |
| [Delivery and presentation](presentation/README.md#formal-scope-and-controls) | 12 Mac and 20 Windows delivery cases check saved status and receipt. Twelve notice schedules per platform exercise missing words and competing background work. The state checks cover 672 Mac menu cases, 2,016 Windows pill and tray combinations and 2,352 Windows cue selections. |
| Automatic requests | Each saved provider, legacy missing provider and one unknown string × each selected provider × queued retry or recovery. 240 Mac and 198 Windows runs use a real store, queue, scanner and router with scripted endpoints. A known mismatch or unknown ID must produce zero calls. A missing ID uses the current selection. Separate [metadata-loss checks](reconciliation/README.md) found an exception to the automatic routing promise. |
| [Local transcription and History](audio/README.md#checking-the-implementations) | Per core, 12,384 small partitions, 35 quiet ties, 225 decode scripts and eight split budgets. A one-minute clip exercises missing speech through retry and purge. Each core also runs 12 histories with working storage and 12 with a refused metadata write. |
| Mac audio tail | All 876 schedules with three ordered deliveries, one landing per delivery in any order, one stop mark, one registration and an optional timeout while parked. Pre-stop audio cannot wake the waiter. Post-stop audio already landed must prevent parking. |
| Mac live audio | All 3,125 five-action strings of three append sizes and two drain outcomes for a 32,000-byte ring. Check retained order, evictions and accepted bytes. Separately check four frame counts × five byte discrepancies × empty or nonempty text and one repeated verdict. |
| Live protocol | 576 Gemini message combinations cover both naming conventions, SMART and VERBATIM, missing or present finals and previews, both completion flags and three warning placements. 63 streaming cases cover four dialect/mode choices, five reply or failure scripts and three frame-count offsets, plus SMART clearing with the same offsets. |
| Live fallback | 21 complete one-second dictations cover those five scripts for four dialect/mode choices and one SMART clear. Compare the simulated microphone waveform to the recording, sent bytes or their accepted prefix on failure, and the complete clip handed to batch. Verify one insertion on success and none for clearing. Four additional late-final cases exercise the weaker Gemini ordering contract. |
| Sample representation | All 65,536 signed Int16 values in one odd-stride permutation plus a repeated endpoint. Mac checks Parakeet conversion and capture serialization at packet sizes 1, 1,600, 4,095, 4,096 and 4,097. [Windows](../windows/tests/WhisperJot.Core.Tests/Transcription/FlacEncoderTests.cs) uses the last four sizes, checks each visible prefix while writing, then compares raw, WAV and independently decoded FLAC payloads. These are value and packet-boundary checks, not all waveforms or power-loss durability. |
| Dictionary | Each core checks 4,096 combinations of two ordered rules over a/b and four space-separated tokens from a, b, aa and a_b. First matching rule wins and output is never substituted twice. |
| Mac insertion | Five AX results × 32 combinations of initial and later secure input, posting permission, submit permission and same app. The scripted paste is immediately read. Check pasteboard writes, keystrokes, Return and the reported outcome. |
| [Windows typing](typing/README.md) | Core checks 1,024 five-symbol inputs × sizes 1–10. The isolated adapter covers every 16-bit code unit, 462 boundary samples, 728 whole-batch refusals, 62 partial counts, 127 focus schedules, 84 paste-only cases and three paste shortcuts. |
| [Transcript cleanup and display](text/README.md) | Mac checks 132,496 alignment pairs, 832 credit joins, 125 whitespace cases and 22 scripted dictations. Windows checks 64 numeric pairs, 54 negation cases and 36 settings timelines with an isolated cleanup endpoint. |
| [Download and resume](downloads/README.md#implementation-replays) | Each core replays 864 range and failure scripts, four cancellation boundaries and three stall patterns. Both trackers receive progress from completed attempts during a new run. |
| [Local runtimes](runtime/README.md#runtime-probes) | Twelve metadata replays per core, 2,401 Mac actor schedules, 72 Windows device choices, 30 timing comparisons and targeted status, cancellation and idle checks. Native calls are scripted. |
| [Retry timing](timing/README.md) | Swift checks 121 wait decisions including negative delays, ten cancellation positions, 660 wake schedules, 63 monotonic clock sequences and 12 Esc sessions. Windows tests four Esc positions, six wake times, cooperative timeouts and two timed 180-request scripts. |
| [Provider replies](replies/README.md) | Each client checks 3,134 response and status cases plus 88 sessions across six cloud providers. Mac request methods separately build 134 multipart forms. |
| [Request bodies](encoding/README.md) | A ten-minute Mac split, 96 FLAC ranges, four recovery lengths and six WAV durations. Windows checks 4,096 tail lengths, 138 input patterns, a 450-second JSON request and nine OpenRouter selections. Both check 44 binary multipart bodies. |
| [Gemini batch replies](continuation/README.md) | Each client replays 2,179 conversations with 9,967 scripted HTTP exchanges. Separate checks cover cancellation at all five positions, time limits and Unicode joins. |
| [Language and vocabulary fallback](hints/README.md) | Each service runs 608 ordinary scripts and two later dictations per script. Both reach the 180-upload bound in a synthetic trace. Other cases cover all 15 unmapped subsets, format errors, daily quotas and a Mac language change between parts. |
| [Screen terms](screen/README.md) | Both cores replay 80 schedules and 720 Dictionary budgets. The Mac also checks 7,812 ranking cases, 88 field ranges, 20 combined budgets, 300 collection cases and the live wait expiring before batch transcription. |
| [Dictionary portability](portability/README.md) | Each store exports 820 rows and imports files from both platforms. Checks include 30 file formats, 2,003 unique keys over four passes, effective corrections, conflicting Unicode keys and Windows import and export feedback. |
| [Reindex and retention](reconciliation/README.md) | Each platform checks 324 overlapping retry and retention schedules, 60 deletion cases, 240 automatic destinations, 120 routing controls, six requests selected before reindexing and six repeated-timeout sequences. |
| [Playback and History actions](playback/README.md) | Swift renders the audio control on all model edges, tests 24 retention schedules and 16 dismissals and checks callback identity with silent decoders. Windows checks 128 service choices, 12 Copy and Delete orders and eight recycled buttons. |
| [History editing and deletion](deletion/README.md) | Both cores replay 60 retry and edit orders, 48 deletions and 16 interrupted Delete All subsets. Probes compare Mac sheet state with actual saves and run six Windows editor schedules. |
| [Instance and folder handoff](ownership/README.md) | Real .NET workers replay 132 lock transitions and nine late replies. Compiled probes check 300 Windows activation schedules and 300 Mac URL pairs with platform substitutes. |
| [GGUF files and picker](models/README.md) | Both cores check 42 headers and 92 cuts. The Mac replays 63 model settings transitions. Windows checks 36 supported imports, cancellation, re-import, manifest failures, picker labels and removal. |
| [Learning stores](evidence/README.md) | Each core checks 160 near-capacity batches and 15 persisted age cases. Both exercise 201 distinct refusals. The Windows privacy probe covers 28 deletion schedules. |
| [Process-exit recovery](durability/README.md) | Each platform recovers 20 interrupted recordings and four closed controls in another process. The Mac also checks 41 open-file prefixes and [112 exits during transcription, insertion and History updates](durability/README.md#mac-delivery-and-relaunch). Windows simulates 12 partial write outcomes and compares the decoded batch input. |
| [Paste Last and History Copy](repaste/README.md) | Both cores check 96 last-result histories and 252 literal searches. The Mac adds 480 delivery cases. The Windows page checks Copy and 16 debounce schedules. |

## Whole-app coverage still open

These results cover specific properties. They do not prove either application
correct end to end. In particular, the native test fixtures trust the compiler,
test doubles, OS contracts and file-system semantics. The next verification
work should connect these boundaries.

| Area | Remaining obligation |
| --- | --- |
| Capture, session and History | Resolve the [playback and cached action problems](playback/README.md), [History recovery and retry problems](reconciliation/README.md), [Windows startup and stop failures](reopen/README.md), [microphone findings](mixing/README.md), [capture gaps](capture/README.md), [speech discards](speech/README.md), [sleep and lock failures](sleep/README.md), refused cancellation marker, [retry durability failure](audio/README.md) and [History edit races](deletion/README.md). Extend the [process-exit tests](durability/README.md) to device delivery, real partial writes, late network completions, cancellation of B, repeated suspensions, graceful quit during OS input and overlapping background writes. Establish persistence before every transfer. |
| Network and local models | Resolve [retry timing](timing/README.md), [buffered reply issues](replies/README.md), Gemini completion ordering, [continuation deadlines and spacing](continuation/README.md), [language hints and retries](hints/README.md), [encoding discrepancies](encoding/README.md), [download failures](downloads/README.md), [import inconsistencies](models/README.md) and [runtime ownership](runtime/README.md). Extend to connection setup, reconnection, real transports, provider configuration, other codec inputs, partial disk writes, actual model activation and native inference. The stream checks end at the scripted endpoint. |
| Text and learning | Resolve the [learning-store findings](evidence/README.md), [Dictionary restore and import issues](portability/README.md), [screen reader budget](screen/README.md), [cleanup and display findings](text/README.md), stale Undo and inconsistent Unicode identity. Extend to arbitrary scripts, live Accessibility reads, concurrent evidence updates, interrupted preference writes, vocabulary extraction, model output and preservation of meaning across audio cuts. |
| Insertion and platform code | Resolve the hotkey, clipboard, [Paste Last and History Copy](repaste/README.md), foreground and [typing findings](typing/README.md). Extend to overlapping settings changes, platform timer and hook delivery, native open failures, delayed reads, actual Windows input acceptance and UI Automation. |
| Application surfaces | Resolve the [live settings and retention findings](preferences/README.md), [startup findings](startup/README.md), [instance and folder handoffs](ownership/README.md), [headless failures](headless/README.md), [History action mismatches](history/README.md), [recording display findings](hud/README.md) and [delivery and notice errors](presentation/README.md). Extend to real OS preference persistence, updater scheduling, credentials, permission prompts, rendering, accessibility, the Windows shell, native console and platform shutdown. |
