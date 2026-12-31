# Mac dictation lifecycle

Run [verify-dictation.sh](../../scripts/verify-dictation.sh) from the root with
the [Mac toolchain](../../AGENTS.md), Python 3.9+ and [Lean 4.37.1](../hud/README.md#running-lean).
Run Swift suites serially. The Dictionary fixtures share the test host’s
preferences. All audio, network replies, key events and sleep notifications
are scripted. Clipboard tests use fake or private pasteboards.

The [checker](check_lean.py) builds fresh modules, audits 84 named theorems
and reduces 2,948 distinct concrete equalities. These extend the 207
[session](../session/README.md), [pill](../hud/README.md),
[dictation](../dictation/README.md) and [reliability](../reliability/README.md)
theorems. Multiple Swift cases can correspond to the same abstract execution.
The model, event translation and replay assumptions matter more than the count.

## Proofs and replays

| Module | Theorems | What the checks cover |
| --- | ---: | --- |
| [Gesture](Gesture.lean) | 12 | Start and lock boundaries, early modifier chords, Escape, stale end and reset notices, and timer ownership over arbitrary input histories. The same press can arm multiple timers. An old callback cannot expire a later window. |
| [Interruption](Interruption.lean) | 15 | Once sleep or termination interrupts capture, finalization or transcription, later stop, wake, retry and answer events cannot lead to foreground insertion. The stop callback commutes with an early wake for a sleep-interrupted session. Recovered rows remain settled. |
| [Clipboard](Clipboard.lean) | 16 | Marker and revision ownership, filtered snapshots, rapid overlapping pastes and delayed failures. A superseded failure cannot copy over a newer paste. A restore cannot reintroduce a concealed item. |
| [Continuation](Continuation.lean) | 10 | The inline wait needs positive time remaining on wake. Continuations spend a single monotonic budget, preserve opaque tokens and retain earlier words through later failures. Cancellation can discard partial words. |
| [Hints](Hints.lean) | 12 | Vocabulary and language fallback order, distinct request profiles, suppression only after a Dictionary attempt and a successful bare request, and the per-stage attempt bound. Authentication failures, unsupported media and daily quota do not advance to another hint profile. |
| [Turn](Turn.lean) | 14 | Preview erasure, authoritative final order, SMART replacement and clear, independent end-send and reply completion, failure precedence and ordered packet delivery. Includes an explicit late-final counterexample. |
| [Lifecycle](Lifecycle.lean) | 5 | Hands-free stop during warmup, interruption of a busy session, SMART clear through validation, the limit of observable completion and the combined 180-send ceiling per audio segment. |

### Hotkeys, suspension and clipboard

The checker reduces all 31 [hotkey scenarios](../../shared/vectors/hotkey-grammar.json).
Swift replays the generated router traces on all four Mac keys, plus 16
same-press schedules that race a retired timer with a new tap window.
The processor receives classified input edges. The proof assumes increasing
press and window identifiers, a monotonic clock and no integer wrap. The
test does not install an event tap.

[The new Swift replay](../../macos/JotCore/Tests/JotCoreTests/LifecycleVerificationTests.swift)
uses 160 sequences of sleep, wake, release and termination while a stop
callback is pending. It checks stop counts, local audio, History-only
delivery, repeated wakes and refusal of new recording during shutdown.
The [sleep probe](../sleep/README.md) separately checks observer wiring
and held and locked recording. The [additional replays](../../macos/JotCore/Tests/JotCoreTests/SleepVerificationTests.swift)
gate a reply, an Accessibility result and a clipboard promise. A reply
after an interruption becomes a History-only result. A pending desktop
step needs current permission and a known field cannot change or disappear.
A refusal restores the original clipboard immediately only while the
revision and marker match. An already posted keystroke, the exact OS
sleep boundary and a target change that the OS never reports are outside
these checks.

[ClipboardVerificationTests](../../macos/JotCore/Tests/JotCoreTests/ClipboardVerificationTests.swift)
replay 232 serial traces, 48 overlapping orders and 16 failed-post
schedules with fixed and promised writes. Swift also exercises private
AppKit pasteboards. A restore checks both revision and marker. The model
treats a successful conditional replacement as one operation and assumes
strictly increasing revisions. It cannot exclude a copy between the native
change-count check and clear, or prove which app read a promise.

### Uploads and transcription

The [wake probe](../timing/mac.py) runs 660 schedules. All 87 admitted
waits that woke at or after expiry now stop before another send. The Swift
continuation replay checks 63 duration pairs and cancellation at each
round, including a transport that returns a buffered answer or throws
another error after cancellation. A clock budget is local to one
interaction. Transport, encoding and OS scheduling are not globally bounded.

The 2,179 [continuation scripts](../continuation/cases.py) compare request
tokens, final and partial text, and failure. Lean abstracts word-bearing
fragments into lists. The Swift tests also check exact joining, spacing and
Unicode. The five-round and two-send limits compose with up to six hint
profiles at each of three stages. The [hint tests](../hints/README.md)
exercise 608 fallback scripts and subsequent dictations, plus twelve new
cases placing a terminal refusal at each profile. The 180-send fixture
exercises the upper bound with a scripted transport. Real service timing,
billing, actual language recognition and server-side behavior remain open.

### The remaining live-ordering risk

The focused command replays 170 ordered live turns through the production
decoder with a scripted transport, and checks the existing four-dialect
completion and fallback cases. It separately proves that arrival of all
audio is insufficient to know whether another server text update is coming.
The [Live Transcribe guide](https://aistudio.google.com/docs/live-api/live-transcribe)
uses either completion flag to end a turn. The
[Live API reference](https://aistudio.google.com/api-reference/live) gives
no ordering guarantee for input transcription relative to other server
messages. Checked 2026-12-30.

The regular suite now runs the late-input regression. To isolate it, run

```bash
JOT_VERIFY=1 ./macos/scripts/test.sh --filter LiveVerificationTests/testCompletionBeforeTheLastInputTranscript
```

For Gemini, a completion leaves the socket open for 350 ms within
the original finish deadline. A later final restarts this interval. The
eight regression cases deliver a final after 250 ms, in both modes and
with either completion flag, alone or with a first segment. The extra
100 ms is scheduling headroom. A missed deadline falls back to the
recording. Input arriving after this interval remains a risk. There is
no observed production trace or documented bound on lateness.

## Negative controls

In disposable copies, Lean rejected removing timer ownership, permitting a
zero-budget retry, returning partial text after cancellation, allowing an
old paste to claim the current revision, promoting previews, forgetting sleep
after an early wake, retrying unsupported media and cancelling a pending
hands-free lock. The Swift tests also reproduced the timer and clipboard
races, expired resends, cancelled replies, wall-clock dependence and the
extra media and quota requests before the corresponding fixes.
