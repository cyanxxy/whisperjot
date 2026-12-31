# Sleep, lock and late dictation results

Closing a laptop while a transcript is pending can leave a different
window focused after wake. The Mac [interruption rule](../../docs/design/macos-0.4/delivery.md)
follows an accepted dictation through capture, recognition and delivery.

These tests use synthetic audio, private temporary folders, scripted
services and keyboard, clipboard and insertion spies. They do not put the
machine to sleep or type anything into a real window.

## Mac sleep now queues for History

The main-queue observer calls the coordinator synchronously. An active
recording is finalized to disk, marked queued and held out of retry
drains until wake. An early wake releases the row as soon as the stop
finishes. The service uses the retry path, which writes History without
calling the insertion adapter. The test drives a competing drain before
wake, repeats the wake notification and checks that the service is
called just once. An offline reply leaves the recording queued.

[The observer probe](mac.py) compiles both main-queue callbacks and
checks the sleep and wake calls. The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/SleepVerificationTests.swift)
exercise their effects. A separate test delivers sleep during an
existing stop followed by wake before the stop completes. Later tests pause an active Live or batch reply, a fallback, a
manual paste or a promised clipboard read. They also replace a folder's
metadata during delivery. They verify words and partial status in History,
refusal of stale edits, the previous clipboard, the insertion count and
the absence of Return. New work and automatic drains pause while asleep.
A wake can resume pending work but never restores a previous session's
permission to type. Physical suspension, actual network timing and the
effect of a posted keystroke remain open.

## Original Mac reproduction

[Requirement F15](../../docs/design/product-reliability.md) calls for
finalizing the recording, queuing transcription for wake and saving the
result to History. The [sleep observer](../../macos/App/Sources/DictationController.swift)
schedules a main-actor task. If the coordinator is recording when that
task executes, it calls the same `handle(.finalize)` as an ordinary release.
The [coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
can start a batch request immediately or use a live result. The ordinary
[insertion path](../../macos/JotCore/Sources/InsertionEngine/InsertionCoordinator.swift)
targets the current foreground app.

1. Begin in process 41. Record one second of synthetic input.
2. Deliver the sleep action while still recording. Hold the reply while
   the coordinator closes the CAF and waits for text.
3. Change the simulated foreground app to process 42. Release the reply.
   The insertion spy receives the transcript in process 42. History
   records an insertion and retains the full recording.
4. Repeat with process 41 still in front and automatic submission on.
   The Return callback runs after the insertion. Secure input instead
   blocks insertion and keeps the text in History.

The original probe compiled the asynchronous sleep task with
[an action recorder](Observer.swift). It changed the simulated
state between notification and task execution. All 49 pairs of idle,
warming, held, hands-free, finalizing, transcribing and inserting are
inputs to that observer check. Some pairs would need other intervening
events. The native tests use the two stable recording states.

The [Swift replays](../../macos/JotCore/Tests/JotCoreTests/SleepVerificationTests.swift)
apply the observed action to the production coordinator. They run the
real audio engine with a scripted microphone, check the samples on disk,
check live PCM when applicable and reread the History index after a rebuild.
The recognizer replies only after simulated wake, except for an immediate
offline error. Each row below covers both held and hands-free recording
and three destinations, unchanged, different or secure.

| Path | Batch requests before wake | Insertions at wake | Return callbacks |
| --- | ---: | ---: | ---: |
| Batch success | 6 | 4 | 2 |
| Live success | 0 | 4 | 2 |
| Live falls back to batch | 6 | 4 | 2 |
| Batch reports offline | 6 | 0 | 0 |

Across 24 sleep cases, 22 started a batch attempt before wake or inserted
text after wake. Six insertions targeted the other process. The six offline
cases queued the recording after the attempted request failed. The two
secure live cases did neither of the prohibited actions. All 24 ordinary
release controls behaved as expected. The test only observes the application
request to transcribe. It cannot say whether the OS lets a real network
request finish before sleep.

## Windows hook refresh can precede the lock decision

The [workstation watcher](../../windows/src/WhisperJot.Platform.Windows/WorkstationEvents.cs)
reports lock and suspend on its own thread. The
[service bridge](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
asks the [keyboard hook](../../windows/src/WhisperJot.Platform.Windows/KeyboardHook.cs)
to refresh, then posts the workstation lock action to the coordinator.
The refresh is an asynchronous thread message. The hook thread can finish
its work between those two posts.

1. Start a held dictation. After 1.25 seconds, the workstation watcher
   receives a lock or suspend message.
2. The hook refresh observes that the binding is up. The
   [hotkey router](../../windows/src/WhisperJot.Core/Hotkey/HotkeyRouter.cs)
   repairs the missed release. Its finalize intent enters the owner's
   queue before the workstation action.
3. The [coordinator](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs)
   starts finalizing. When the lock action runs, the session is past
   warming or recording, so the copy-only flag stays off.
4. Resume with another window in front and let transcription finish.
   The [insertion ladder](../../windows/src/WhisperJot.Core/Insertion/InsertionCoordinator.cs)
   types into that window. Both audio and metadata survive.

The [portable probe](windows.py) compiles the production message selection,
subscriptions, service handlers and post-install resynchronization with
[simulated devices](WorkstationTests.cs). The test invokes the real Core
keyboard, coordinator, session metadata writer and insertion ladder. It checks 132
message and subtype combinations and 504 dictations. The latter cover all
seven bindings, lock or suspend, held or hands-free mode, immediate or
delayed stop, three refresh orders and three destinations after wake.

| Schedule | Runs | Missing copy-only flag | Typed after wake |
| --- | ---: | ---: | ---: |
| Workstation action posted before repaired release | 168 | 0 | 0 |
| Key still down on the first refresh | 168 | 0 | 0 |
| Repaired release posted first | 168 | 84 | 56 |

In the last row the 84 hands-free sessions remained protected. Of the 84
held sessions, 28 had no foreground window and fell back to the clipboard.
The other 56 typed the words, half into a changed destination. All 504
cases stopped exactly once and issued one simulated request. In a separate
disposable copy, posting the workstation action before requesting a refresh
prevented every violation in this matrix.

## Model and limits

[check.py](check.py) explores 204 Windows states and 364 edges across four
initial combinations of lock mode and physical key state. It separates
the watcher, hook, worker completions and owner FIFO. The graph reaches
six terminal states. No explored schedule stops twice or loses a result.
The ordering counterexample above reaches typing after wake. Requiring
the lock post first removes it. Mutations that drop copy-only protection
or permit repeated stops produce counterexamples. The Mac decision model
also checks the effect of secure input and retargeting on Return.

The Windows model allows one successful hook reinstall per refresh, a
single dictation and a successful, nonempty reply. It assumes FIFO owner
dispatch and a usable foreground field after wake. Native replays also
cover absent foreground windows. The Mac probe substitutes for workspace
notification delivery. Neither probe covers hardware suspension, the
duration of OS scheduling pauses, user switching, repeated power events,
native input delivery or the probability of a particular timing.

## Reproduction

Run `./scripts/verify.sh` or run these commands individually from the
repository root. The model and both native test groups currently report
the counterexamples above.

```bash
export JOT_SLEEP_RULE="$(python3 verification/sleep/mac.py)"
python3 verification/sleep/check.py
python3 verification/sleep/windows.py
JOT_VERIFY=1 ./macos/scripts/test.sh --filter SleepVerificationTests
```
