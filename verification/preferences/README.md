# Settings changes during dictation

A successful settings write does not establish that the keyboard hook,
background work and next launch will all use the same value. These
checks follow the changes through those boundaries with isolated
preferences and synthetic recordings.

The Windows credential probe runs the key presence check used by Privacy
and Transcription with a simulated unavailable logon session. It checks the
missing and present cases after access returns. It uses no real credentials.

## Mac settings recheck for 0.3.0

The Mac probe now compiles the login-item wrapper against a local
Service Management spy. It checks pending approval, withdrawal, duplicate
registration, external status changes and refused operations. It never
registers a login item on the test Mac.

The Mac results below for retention and the pending tap describe the original
reproductions. On the current Mac code, all 60 delayed sweeps used the
current retention choice and no pending tap locked after changing the key
or turning double-tap off. The Windows findings are separate.

## An old sweep can delete newer audio

1. Choose **Never**. Leave the resulting audio cleanup task queued.
2. Change retention to one day, seven days, 30 days or forever.
3. Create a recording with a completed transcript under that new policy.
4. Let the old task run. It removes the new recording's audio.

The [Mac setting](../../macos/App/Sources/DesignSystem/SharedControls.swift)
captures the chosen days when scheduling a task. On Windows,
[WhisperJotServices.PurgeExpiredAudio](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
reads the cached days before scheduling the work. Both enumerate the
recordings folder when the work actually runs. Neither limits the
operation to recordings that existed when it was requested.

The [Mac](../../macos/JotCore/Sources/HistoryStore/RetentionPolicy.swift)
and [Windows](../../windows/src/WhisperJot.Core/History/RetentionPolicy.cs)
policies were exercised on all 20 ordered pairs of distinct standard
choices. Each row below runs once per pair on each platform.

| Order | Mac mismatches | Windows mismatches |
| --- | ---: | ---: |
| Old task runs before the change, then record and run the new task | 0 | 0 |
| Change, record, run the old task and then the new one | 4 | 4 |
| Change, record, run the new task and then the old one | 4 | 4 |

In all eight failures per platform the older setting was **Never**.
The transcript survived, but retrying from the recording is no longer
possible. All 60 controls without a transcript retained their audio
on each platform. The files are real and temporary. The scheduler
decides when a queued job starts. These tests do not estimate how
often the delay occurs on a busy machine.

## A Windows notification can reverse a newer choice

A second failure does not need a backlog of cleanup jobs. The
[settings store](../../windows/src/WhisperJot.Core/Settings/SettingsStore.cs)
sends `Changed` after the [document writer](../../windows/src/WhisperJot.Core/Settings/JsonDocumentFile.cs)
releases its file gate. The event carries the snapshot produced by
that caller. The live subscriber uses the supplied snapshot, while
the settings pages re-read the current value.

The two-writer test begins with **Never** and the optional cleanup
pass enabled. A worker switches the pass off, the operation performed
by [automatic degradation](../../windows/src/WhisperJot.Core/Transcription/GeminiCleanupPass.cs).
A barrier pauses delivery of that change. The user selects a longer
retention through the Privacy page handler. The test completes every
sweep from that new choice before allowing the worker to return.
The late notification reinstates **Never** in the running subscriber
and schedules a new sweep. Even a recording created *after both writers
finish* loses its audio. Reopening the settings file shows the user's
correct choice for all four longer policies.

A second replay compares normal and delayed delivery across the 20
ordered policy pairs, changing both the hotkey and double-tap setting
as well. All 20 ordinary orders agreed. All 20 delayed orders left
the hook and retention cache stale while the page and file agreed
with the user. Four deleted newly created audio.

## A pending tap outlives its binding

Enable double-tap and press at 0 ms. Release at 125 ms. At 250 ms,
change the dictation key, disable double-tap, or do both. At 375 ms
press the currently selected key. Hold it for at least 500 ms and
release. This occurs inside the original window, independent of the
[delayed timer finding](../README.md#hotkeys-and-unexpected-recording).

Both [Swift](../../macos/JotCore/Sources/HotkeyEngine/HotkeyProcessor.swift)
and [C#](../../windows/src/WhisperJot.Core/Hotkey/HotkeyProcessor.cs)
accept the new press as a second tap without checking whether the
original binding is still selected and enabled. The result is a
locked hands-free recording after both releases.

| Second press | Mac locked | Windows locked | Expected |
| --- | ---: | ---: | --- |
| Same key, still enabled | 4/4 | 7/7 | Locked |
| Different key, still enabled | 12/12 | 42/42 | Unlocked |
| Disabled, same or different key | 16/16 | 49/49 | Unlocked |

The test treats a change as effective once the router has received it.
The Mac standalone probe executes the settings binding and router.
[HotkeyVerificationTests](../../macos/JotCore/Tests/JotCoreTests/HotkeyVerificationTests.swift)
also feeds the intents to the actual Swift coordinator. The Windows
probe connects General page changes to the keyboard classifier, router
and coordinator, including the modifier and trigger edges of combo
keys. No physical input is posted.

## Windows can replay the displayed switch instead of the edit

Open the app while its settings document is temporarily unreadable.
Turn a switch on. Before the file becomes readable, change what the
service supports. The page now shows the unavailable control as off
while keeping its stored choice. Release the file and make a different
edit to cause replay. The queued function in
[DictationPage](../../windows/src/WhisperJot.App/Pages/DictationPage.xaml.cs)
reads the current control when replayed.

Two of 12 cases lost an enabled choice on reopen, one for Smart
transcription and one for the speech detector. The tone switch passed
because it passes the Boolean value into the store. The cases combine
the three switches, both desired values and whether the control becomes
unavailable. The previously saved idle limit survived every replay.

## An Advanced change can be only partly saved

The [Apply handler](../../windows/src/WhisperJot.App/Pages/AdvancedPage.xaml.cs)
validates before writing. Across nine providers and eight combinations
of valid and invalid model fields, all 60 rejected forms left the file
alone. Six of 12 accepted forms exposed an intermediate document with
the new Gemini models and the old provider-specific choice.

For each of those six providers the probe then refused the second
replacement by reserving the temporary filename as a directory inside
the sandbox. The page reported “Applied” in all six cases. The new
Gemini fields persisted, but the selected service's model was missing
on reopen. This checks persistence and feedback. No request goes to a
service.

## Formal evidence and limits

[check.py](check.py) extends the [two-writer model](../settings.py)
through the subscriber and hook queue. One background writer changes
the cleanup preference. The other performs two serial UI edits, first
the key and then retention. Exploration found 1,136 states and 2,332
edges. All 12 distinct terminal states retained all three edits in
memory and on disk. Seven also had the right live values. Three had
stale retention, one a stale hook and one both. Counts are distinct
states, not probabilities. Ignoring older snapshots at consumption
eliminates the mismatches in a comparison model. Removing the atomic
comparison loses a stored update.

[Z3](prove.py) checks 16 properties of notification order, switch
assignments, idle-time clamping, tap eligibility and retention. Five
negative controls require a stale callback, ambiguous disabled display,
wrong replay, unwanted lock and an old sweep erasing new audio.
Version ordering and captured Boolean assignments are reference rules.
The model assumes atomic individual file replacements, no reversion
of an assigned bit, one settings store and no interruption. The
retention arithmetic covers nonnegative recording ages without
date overflow. The native fault tests separately exercise failed
reads and writes.

- [Mac probe](mac.py) and [Swift driver](Preferences.swift) compile the
  selected settings accessors, observable bindings, hotkey grammar,
  file layout, metadata and retention code. A unique
  [defaults suite](https://developer.apple.com/documentation/foundation/userdefaults/init%28suitename%3A%29)
  isolates all 4,096 assignments of 12 switches and 256 idle limits.
  Re-reading through new defaults handles checks the live domain.
  Physical persistence across a reboot is outside this test.
- [Windows probe](windows.py), [adapters](Adapters.cs) and
  [tests](PreferenceTests.cs) compile the page handlers and the hotkey
  and retention portions of the subscriber against Core. The control
  adapters deliver value changes during refresh as well as user edits.
  All 4,608 capability and switch combinations, 98 individual edits
  and eight startup result cases passed. The probes replace WinUI, OS
  launch registration, capability detection, hook delivery and scheduling.
  They do not access the user's settings, real credentials or microphone.

In disposable copies, reversing a Mac sound preference caused 2,048
wrong reads. Windows detected an unsupported switch showing as on,
a reversed sound setting and a reversed startup warning.

## Reproduction

Run `./scripts/verify.sh`, or run the commands below at the root on a Mac
with the project toolchains. The model and native probes return failure
for the open findings. The symbolic checks pass.

```bash
python3 -m verification.preferences.check
python3 -m verification.preferences.mac
python3 -m verification.preferences.windows
JOT_VERIFY=1 ./macos/scripts/test.sh --filter testChangingBindingOrDisablingLockEndsTheOldTapWindow
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.preferences.prove
```
