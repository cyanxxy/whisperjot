# History playback and actions during refresh

The Mac detail sheet can lose its Stop button while a clip is active and
can leave playback errors unexplained. On Windows, a cached History row
can still copy deleted words or name an outdated Retry destination. The
[Windows page](../../windows/src/WhisperJot.App/Pages/HistoryPage.xaml)
has Copy, Fix, Retry and Delete. It has no playback command.

All recordings are synthetic and use temporary folders. No audio plays,
no real clipboard is read or written, and no service receives a request.

## Mac playback during retention

Open a retained recording and press Play Audio. Let an audio sweep
remove the file and re-evaluate the detail sheet. The
[audio button](../../macos/App/Sources/Windows/HistoryWindow.swift)
checks for a file *before* checking the player's state. It shows
“Audio removed by retention policy” with no Stop action, even though
the controller still owns an active player. Dismissing the sheet stops
it. This checks control availability, without assuming that every
decoder continues playing after removal.

The [probe](Playback.swift) checks two-day-old complete and partial
recordings under Never, Forever, one day and seven days. It runs the
[production sweep](../../macos/JotCore/Sources/HistoryStore/RetentionPolicy.swift)
before Play, during playback or after completion. Of 24 cases, three
removed Stop while the simulated device was playing. These were Never
with complete words and the one-day setting with either kind of text.
In all nine cases that removed the file, an already opened AVAudioFile
reader still read all 16,000 frames. The original transcript survived.

In a separate test, 16 deletion schedules combined a successful folder
move or a refused deletion, active playback or three kinds of pending
completion, and two delivery orders. The sheet dismissed and the player
stopped in all 16. The probe executes the production folder move on the
success path and substitutes for index writes. It explicitly delivers
the SwiftUI [disappearance callback](https://developer.apple.com/documentation/swiftui/view/ondisappear%28perform%3A%29).

## Playback failures have no visible explanation

The player ignores a thrown initializer error and a false result from
[play()](https://developer.apple.com/documentation/avfaudio/avaudioplayer/play%28%29).
The [delegate](https://developer.apple.com/documentation/avfaudio/avaudioplayerdelegate)
clears state on both successful and unsuccessful completion and on a
decoding error. In all four injected failures, the sheet returned to
the same Play Audio label as after normal completion, with no error
message. A zero-byte CAF also remained eligible for Play Audio. The
actual AVAudioPlayer initializer rejected it in this run.

## Conditional risk from a delayed completion

The controller saves an [ObjectIdentifier](https://developer.apple.com/documentation/swift/objectidentifier)
and compares it on the main actor. Swift only guarantees that identity
during the object's lifetime.

1. Complete playback A and queue its callback.
2. Stop and release A. Start playback B before A's callback runs.
3. If B receives the same identifier, the old callback clears B's state.

The simulated device reused the identifier in 768 of 768 trials across
three completion types. A second probe used actual
[AVAudioPlayer objects](https://developer.apple.com/documentation/avfaudio/avaudioplayer/init%28contentsof%3A%29)
and the controller's original main-actor task. It substituted only a
successful start for audible playback and explicitly invoked the finish
callback. All 128 released-first trials reused the identifier and lost
the new state on this machine. All 128 controls that retained A through
B's allocation preserved B. Allocation and callback ordering can vary.
These counts do not estimate the rate in ordinary use.

## Windows actions before a refresh finishes

### Copy after deletion

The [Delete handler](../../windows/src/WhisperJot.App/Pages/HistoryPage.xaml.cs)
removes the folder and index row, then requests a refresh. Copy still
looks up the previously displayed row. Four of twelve orders copied the
deleted words and reported success. The failing orders were `DCON`,
`DCNO`, `DOCN` and `ODCN`. D is Delete, C is Copy, O completes an older
query and N publishes the post-delete list. D must precede N. The test
checks that the real folder and database row have disappeared before
issuing Copy. Once N ran, no removed row remained available.

### Retry can name the previous service

The [main window](../../windows/src/WhisperJot.App/MainWindow.xaml.cs)
caches pages. Change the selected service, return to History and press
Retry while its new list is being read. The visible row can still say
“Retry to use” the previous service. The actual retry uses the current
selection, as the [privacy contract](../../docs/PRIVACY.md) specifies.

The tests start with one queued OpenAI recording and choose each of
the eight other initial services. Switch to each different destination
and click on either side of refresh completion. All 64 early clicks
named the wrong service. Fourteen named an on-device model when the
newly selected service was in the cloud. All 64 later clicks agreed
with the selected service or no longer named an alternative. The
probe records the actual request context and manual-retry flag.
Background drains are excluded so the row is still available to click.

The [Windows binding](../history/windows.py) compiles the page's lookup,
settings notification, Retry, Delete and Copy handlers with Core. It
runs the [action tests](HistoryActions.cs) using synthetic control tags,
a clipboard double and controlled refresh completions. Eight further
schedules delayed the Retry result, gave its button to a different
row and checked the new enabled state. They combine both states of
the new button, success or timeout, and keeping or deleting the old row.
All eight passed. The probes do not render WinUI or measure the time
a stale button remains clickable.

## Formal evidence and limits

[model.py](model.py) explores 76 states and 408 transitions with two
recordings, at most two pending delegate messages and distinct player
identities. It merges equivalent histories and checks every outgoing
step. [mac.py](mac.py) passes those paths to Swift, compiling the
production player and SwiftUI button with a silent device and controlled
callback queue. Each path checks the selected row, files, playback
ownership, number of pending messages and offscreen control. All 408
agreed, including the missing Stop state.

| Code | Event |
| --- | --- |
| A, B | Open or switch rows |
| P, S | Play or stop from the visible button |
| E, R | Opening fails or the device refuses to start |
| F, N, X | Successful finish, unsuccessful finish or decode failure |
| D | Deliver the oldest pending callback |
| W, U, C | Remove audio, refresh the same row or close the sheet |

The shortest missing Stop trace is `APW`. Keeping Stop visible while
playing eliminates this violation in the comparison model. Controls
that ignore player identity or skip stop on dismissal fail. [Z3](prove.py)
checks 16 properties of player identity and generation counters, button
visibility, ordering of Copy and Delete, and the interval in which the
named service differs from the current selection. Seven negative
controls require counterexamples. The generation and revision checks
are reference rules. The analysis assumes serialized owner actions,
unbounded integer counters and immediate model transitions. It does
not verify hardware output, OS interruptions or arbitrary task delivery.

In disposable source copies, allowing an old completion to clear any
player broke 24 of 408 Swift transitions. Always enabling a recycled
Windows button failed the restoration control.

## Reproduction

Use `./scripts/verify.sh`, or run the commands below from the repository
root with the project toolchains. The model and native probes report
the open issues. The Windows command also covers earlier History tests.
The symbolic checks pass.

```bash
python3 verification/playback/model.py
python3 -m verification.playback.mac
python3 verification/history/windows.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.playback.prove
```
