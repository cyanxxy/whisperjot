# Startup and settings verification

Run the following checks separately or use [the full command](../../scripts/verify.sh).
The probes use isolated test data. The Mac launch probe compiles Swift and
requires XcodeGen. The Windows tests exercise portable Core on .NET 10.

```bash
python3 verification/startup/probe.py
./macos/scripts/test.sh --filter 'StartupVerificationTests|OnboardingPolicyTests|AccessibilityTrustTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*StartupVerificationTests' --minimum-expected-tests 7)
```

## Windows provider selection

The [native reproduction](../../windows/tests/WhisperJot.Core.Tests/Settings/StartupVerificationTests.cs)
saves each of the nine providers, makes the settings file temporarily
unreadable during construction, then releases the file before starting
a new dictation. It connects the real coordinator and router to a separate
scripted endpoint for every provider.

The original startup path used temporary defaults and sent all eight
non-Gemini selections to the Gemini stub. The current service factory
waits for the saved provider before constructing the coordinator or
recovery queue. The [settings tests](../../windows/tests/WhisperJot.Core.Tests/Settings/SettingsStoreTests.cs)
cover four 250 ms waits on a virtual clock, a read that succeeds after
the lock clears, persistent refusal, and invalid settings across launches.
A malformed file, missing provider or unsupported service stays in place,
so restarting again cannot turn the error into a fresh installation.

The [headless probe](../headless/probe.py) also runs the startup check
with a Gemini key available and corrupt or unsupported local settings.
It checks that no service starts and the data folder lock is released.

This establishes the routing decision at the service boundary. A real
request also depends on credentials, connectivity, speech detection and
other setup. No real service, Credential Manager or microphone was used.

## Windows deferred Dictionary edits

1. Save an existing word. Reopen the Dictionary while its file is unreadable.
2. Add a new word and retain its ID. Allow reads to succeed again.
3. Edit or star the word by its ID, try a duplicate addition, or add an
   unrelated word. Reopen the store and check its contents.

[DictionaryStore.Add](../../windows/src/WhisperJot.Core/Settings/DictionaryStore.cs)
creates an ID inside the function that the document store replays. The
replayed addition had a new ID in all four cases. An edit or star using
the original ID could no longer find the word. With those operations or
a duplicate add, the triggering change returned the same document, so
the save was skipped. Only the original existing word survived reopening.
Adding an unrelated word persisted all three words, with the changed ID.

## Mac legacy recordings

[IdentityMigration](../../macos/JotCore/Sources/Support/IdentityMigration.swift)
sets the completion flag after a failed move. The probe tries both legacy
identities with and without a preexisting data folder, first with working
moves and then with a single refused move. All four normal migrations
succeeded. In each refusal case the next launch skipped migration even
though moves were available again. The test audio survived under its old
path, outside the new History scan. Existing destination audio was unchanged.

[probe.py](probe.py) compiles the migration code up to the credential routine,
substituting in-memory preference domains and an isolated legacy root.
The credential routine is excluded. File enumeration and successful moves
use real temporary directories. The refused move is an injected error.
Eight combinations of existing and legacy retention settings also check
destination precedence, old-domain disposition and a repeated launch.

## Interruption during formatting migration

[FormattingSettingsMigration](../../macos/JotCore/Sources/Support/FormattingSettingsMigration.swift)
performs several separate writes. [MigrationProbe.swift](MigrationProbe.swift)
saves the preference state after each write, then reruns the migration from
that state. Originally, seven of 49 prefixes disagreed with uninterrupted completion.
The current migration saves the cleanup decision before removing either
input and resumes cleanup on restart. All 79 new prefixes agree. This
models a persisted prefix, without assuming that UserDefaults guarantees
the order of physical writes. The original cases were as follows.

- A user who deliberately chose verbatim has the old option removed
  before the completion flag is written. Restarting there selects smart
  mode because the old option is absent.
- For an automatically disabled user, clearing the trip record before
  completion can make a restart interpret the old value as deliberate.

This models any prefix surviving. It does not show which intermediate
states macOS actually flushes on a crash. With real isolated preference
suites, the [Swift tests](../../macos/JotCore/Tests/JotCoreTests/StartupVerificationTests.swift)
check 90 completed runs across old and new values, trip counts zero to
four and both completion-flag states. Every later choice survived a rerun.

## Updater and first launch

The probe checks [project.yml](../../macos/project.yml) through XcodeGen
and the generated [Info.plist](../../macos/App/Info.plist). Both must
include the same nonempty microphone purpose string and disable automatic
checks by default. Release builds enable the hardened
runtime and disable Xcode’s injection of base entitlements to keep
debugger access out of local packages. Source builds must have empty feed
and public-key settings. The probe compiles the unchanged
[AppUpdater](../../macos/App/Sources/AppUpdater.swift) with the actual
UpdateFeed and a [Sparkle test double](Sparkle.swift). It runs five bundle
configurations with absent, off and on saved choices in separate processes.
Only a complete HTTPS configuration created the controller. Startup
preserved the saved setting and issued no manual check. The enabled cases
check 60 reminder transitions, including manual checks and user attention.

The test double follows the [Sparkle customization guide](https://sparkle-project.org/documentation/customization/)
and 2.10.1 headers reviewed on 2026-12-26. It records app calls. It does
not prove what Sparkle schedules, execute real networking, install an
update or test notification rendering.

The Swift suite explores the 80 reachable onboarding states to a fixed
point. Each includes the current screen, Back stack, selected key and
Globe conflict. It checks ordered progress, Back navigation, optional
screen visibility and the resume stack. It also checks 144 readiness
combinations and all eight saved steps on both new and returning installs.

For each readiness combination, the tests compare the shortcut gate,
the practice blocker and the recommended repair. Separate cases cover
returning directly to practice or review after a repair, ignoring a stale
Continue action, restoring a saved provider and checking the destination
and contents of a practice dictation. The permission guide tests simulate
macOS 26, 27.0–27.2 and 27.3 with both limited and full grants.

[SetupProbe.swift](SetupProbe.swift) compiles the release startup decision,
Finder reopen handler and setup policy with isolated preferences and a
temporary bundle directory. An inherited completion flag gets one Welcome
screen. Reopening the same copy stays quiet. A replacement with the same
build number gets Welcome again, while a different build is treated as an
update. This relies on the filesystem assigning a different directory
number to a replacement. A move of the original directory preserves it.
The probe also checks resumption, deferral and the menu action wiring.
It does not drive real permission dialogs, Installer or SwiftUI.

## Mac shortcut, microphone and practice ownership

[The setup model](bounds.py) runs as part of `python3 verification/startup/probe.py`.
It explores orders at the boundaries where a callback can arrive late.

- **12,096 tap schedules.** Two starts can succeed, fail or time out.
  Stop precedes the second start. The first generation has one queued
  intent, timer and session notice, each delivered before or after Stop.
  A late worker, old input and a completion that ends the new press are
  three negative controls. [Swift](../../macos/JotCore/Tests/JotCoreTests/ShortcutStartupTests.swift)
  injects the worker and wait boundary, checks a retired worker cannot
  attach a source and drives the real router across restart on all four
  modifiers, with both double-tap settings.
- **600 meter schedules.** Two results, a possible restart while draining,
  a device change, Stop and a request to dictate check exclusive ownership.
  Controls release on failure alone, release before close, let a retired
  completion release its replacement or reopen on a device notification
  after success. [MicrophoneCheckTests](../../macos/JotCore/Tests/JotCoreTests/MicrophoneCheckTests.swift)
  gate an actual scripted graph's synchronous stop after the seventh
  qualifying buffer.
- **75,600 practice schedules.** Two eligible starts, a receipt from
  before entry, another app's start, two delayed receipts, two field
  edits, Try Again and the first hint are interleaved. The
  [Swift driver](PracticeProbe.swift) compiles the shipping
  [attempt tracker](../../macos/JotCore/Sources/Support/PracticeAttempt.swift)
  and the view's result and hint decisions. It checks the selected
  receipt and pending hint after every event. The five controls admit
  an old attempt, compare a truncated date, adopt an earlier receipt,
  follow another app or fire the old hint for a new attempt.

The [setup probe](SetupProbe.swift) also replays the controller's checks
and the setup watch with simulated grants and an inert tap. Repeated
slow starts use a 5, 15, then 60 second retry delay. A controlled clock
checks the deadline boundaries. The menu picker keeps a finished sound
check closed both at rest and during a recording. The
[end-to-end tests](../../macos/JotCore/Tests/JotCoreTests/SetupStartupVerificationTests.swift)
cover 144 access and tap combinations, then drive a successful level
check, revoked queued input, a late grant, a fresh hold or hands-free
start and a gated recognition through real capture, CAF and History.
Practice follows the UUID across a same-second start, another second
and a backwards wall-clock change. A later-dated unrelated entry stays
first in the timeline.

The tap and meter models check abstract orders. Their Swift tests cover
representative schedules. Practice replays every generated schedule with
fake receipt rows and a manually fired hint. None installs a system tap,
posts input, records a real microphone or changes permissions. A signed
app on a physical Mac is still needed for those checks.

## Windows settings concurrency

The [live settings probes](../preferences/README.md) extend the successful
write model through the subscribers. They also check what deferred
handlers actually replay after the settings file becomes readable.

[settings.py](../settings.py) explores 71 states and 100 edges for two
independent assignments through the compare-and-exchange loop and the
serialized file writer. Every maximal schedule ends with both changes
in memory and on disk. Disabling compare-and-exchange or saving a stale
snapshot yields a counterexample. The proof assumes successful storage,
one shared store and no interruption. A separate native check exercises
64 sequences of three switch assignments during read failure, then a
fourth change after recovery. These preserve the provider and all changes
when the fourth operation produces a new document.
