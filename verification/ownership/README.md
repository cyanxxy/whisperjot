# Startup and ownership

A second launch should hand its request to the active app. A new process
that acquires the data folder should be able to trust that the previous
owner has stopped writing to it. The tests separate holding the folder
lock from the lifetime of asynchronous operations.

## An earlier process can change the next owner's History

[The worker](Worker.cs) uses the actual Windows Core
[folder lock](../../windows/src/WhisperJot.Core/Storage/DataFolderLock.cs),
[History store](../../windows/src/WhisperJot.Core/History/HistoryStore.cs),
[retry queue](../../windows/src/WhisperJot.Core/History/RetryQueue.cs),
[recovery scanner](../../windows/src/WhisperJot.Core/History/RecoveryScanner.cs)
and retention rules. Two .NET processes communicate with the test driver
through pipes. The recording is synthetic and the service waits for a
scripted answer.

1. Process A acquires the folder, creates a recording with no transcript
   and starts a manual Retry, a launch drain or recovery. A is set to
   remove audio after a complete transcript. B cannot acquire the folder.
2. With the answer still pending, A disposes its retry queue and releases
   the folder. B acquires it, transcribes the same recording and keeps the
   audio. The metadata and index now both say `new`.
3. Let A's earlier request finish before A exits. B checks the metadata,
   index and recording file again.

Originally, seven of nine late replies changed B's result. The current
worker keeps B's files, transcript and recording intact in all nine
cases. All old tasks finish without an exception. The columns below show
what B originally saw in both metadata and the index. The recording remained except
where marked.

| Earlier work | Complete reply | Partial reply | Timeout |
| --- | --- | --- | --- |
| Manual Retry | `new` | `new` | Failed, text gone |
| Launch drain | `old`, audio removed | `partial` | Queued, text gone |
| Recovery | `old`, audio removed | `partial` | Queued, text gone |

The manual success path checks for a changed transcript. The manual
timeout starts from an older row without words. It can write its failure
over a later result. The drain and recovery paths also publish from
their earlier snapshots. The six old retry and drain tasks encountered
a disposed semaphore after processing the reply. The driver observes
those exceptions and independently checks the saved state. All three
controls that finish A's work before releasing the folder passed.

[WhisperJotServices](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
takes the lock before creating the settings and History stores. Its
shutdown disposes the queue before releasing the lock. The driver checks
that source order and replays those two operations. It does not construct
the entire platform service or simulate how closing a real HTTP client
affects a particular pending request. This establishes a Core behavior
if a callback can complete after release. It does not measure the time
available before a real app process exits. No process writes after death.

## Windows can reopen the older of two requested pages

The original app could reopen History after a later request for Dictionary.
The current app queues redirects during settings loading and startup
recovery. Once it handles the initial link it processes the queued
launches in order. A plain launch keeps the last page selected.

[The entry point](../../windows/src/WhisperJot.App/Program.cs) hands the
later link to the owner. [OnLaunched](../../windows/src/WhisperJot.App/App.xaml.cs)
subscribes to redirects before awaiting startup and processes the original
link afterwards. The oracle gives the newest explicit request priority.
A plain launch should preserve the current page. This follows the
[Windows navigation description](../../windows/README.md) with an
explicit ordering assumption for overlapping launches.

[The binding](windows.py) compiles the entry point, activation subscription,
post-startup page decision, Open, Show and
[ShowPage](../../windows/src/WhisperJot.App/MainWindow.xaml.cs).
[The adapters](Activation.cs) replace app registration, the dispatcher,
the foreground permission call, COM wait, XAML construction and the window.
The driver checks the factory keys against all eight XAML page tags.
It does not register protocols or open a window.

There are ten choices per launch (eight named pages, an unknown page
and a plain launch) and three orders of redirect R, delivery D and startup
completion S. R must precede D. All 300 cases now select the expected
page, including the 70 RDS cases that originally chose an older page.
A separate check delivers two redirects before startup completes and
verifies the order without opening a window before services are ready. Eight maintenance cases cover registration and removal,
packaged and unpackaged decisions, and simulated refusal. For each page
the probe checks a first run with and without a ready service, and an
activation while quitting. The test begins after subscription. COM timing
and redirection before a listener exists remain open.

## Conditional Mac risk during simultaneous launch

[The Swift probe](Launch.swift) uses the
[AppDelegate](../../macos/App/Sources/AppDelegate.swift) decision with
synthetic process lists. One visible peer causes a copy to terminate.
A single launch proceeds through URL handler registration, identity
migration and formatting migration in that order. Those actions are
recorded without running any actual migrations.

[The model](mac.py) calls the compiled decision for each process in
each nonempty subset of three IDs. Every launch becomes visible, makes
one decision, then either stays or leaves. An admitted instance stays
visible through the end. A deferring process remains visible until its
exit step. With these assumptions, the model never admitted two owners.
It could leave no owner when each copy saw another instance before exit.

| Launches | Orders | One owner | No owner |
| ---: | ---: | ---: | ---: |
| 1 | 1 | 1 | 0 |
| 2 | 20 | 12 | 8 |
| 3 | 1,680 | 744 | 936 |

Apple's [running applications lookup](https://developer.apple.com/documentation/appkit/nsrunningapplication/runningapplications%28withbundleidentifier%3A%29)
describes the apps it returns. Whether two separate copies reach this
delegate with those snapshots is unverified. These counts describe the
event model. No real copies were started or terminated.

A separate check runs 300 pairs of URL commands with both arriving before,
one before and one after, or both after the controller becomes available.
The extracted receiver and replay loop preserve the expected actions in
a FIFO test dispatcher. It replaces the main-actor task scheduler and
omits the delayed onboarding step jump. The command recorder cannot start
a recording.

## Lock evidence and bounds

The [Windows driver](windows.py) binds to the repository's .NET 10 Core.
It checks each assignment of three workers to two temporary roots. All
44 legal holder states and 132 acquire or release transitions agreed
with the single-owner model. It also checks all six orders for one folder,
ten concurrent attempts by three ready workers, two independent folders,
and reacquisition after a worker exits with a handle still open. These
tests exercise the .NET implementation on macOS. Real Windows file sharing,
COM delivery and packaged storage locations remain untested.

The reference contracts reviewed on 2026-12-26 were
[FileShare.None](https://learn.microsoft.com/en-us/dotnet/api/system.io.fileshare?view=net-10.0)
and [Windows App SDK instance redirection](https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/applifecycle/applifecycle-single-instance).
[Ten symbolic checks](prove.py) cover lock acquisition, release and
write authority, launch exclusion and page ordering under the stated
assumptions. The proof uses an abstract owner generation to distinguish
successive holders. The app does not store that generation. Five controls
require witnesses for a shared open, stale success, stale timeout, mutual
deferral and reversed page order.

In a temporary copy, allowing one visible peer through the Mac guard
caused the admission probe to fail. Replacing the exclusive file open with
a shared open allowed a second worker to acquire the same root. Both
checks detected the deliberate changes.

## Reproduction

Run `./scripts/verify.sh`, or run each of these commands from the root.
The Windows driver checks redirect ordering and folder handoff. The Mac
driver still reports the simultaneous launch case. All temporary processes
and folders belong to the test driver.

```bash
python3 verification/ownership/mac.py
python3 verification/ownership/windows.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.ownership.prove
```
