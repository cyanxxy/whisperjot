# Mac install: spec

> **Status, 2026-12-25: Part B is built. Parts A, C and D are not.** Update this
> line as they land. The code is authoritative.

## 1. Problem

There are two ways onto a Mac, and each fails quietly.

- **From source** (`macos/scripts/install.sh`) is the only way that works
  today. It needs Xcode 27, and on a Mac that isn't ready it stops with a raw
  build error, or with no message at all.
- **From a DMG** is built and notarized but has never been published. Its first
  user would hit problems the app doesn't handle: it runs happily from inside
  the disk image, and an installed copy opened afterwards quits without a word.

There is also no documented way to remove the app.

### What was checked

| Finding | Evidence |
|---|---|
| The app never checks where it runs from | No use of the bundle path in `App/Sources`; none in `JotCore/Sources` for this purpose |
| The newer of two copies always quits, with only a log line | `AppDelegate.applicationWillFinishLaunching` |
| Opening the app while it runs shows nothing | No `applicationShouldHandleReopen` |
| A failed "Start at login" in setup is only logged | `DoneScreen` in `OnboardingWindow.swift` |
| `install.sh` deletes the old app before the new one is in place | `rm -rf` then `mv` |
| `install.sh` can exit silently while looking up the certificate | Reproduced: a failed `find-certificate` under `set -euo pipefail` ends the script with status 1 and no output |
| With only the Command Line Tools selected, `xcodebuild` fails with a raw `xcode-select` error | Reproduced |
| No GitHub release exists | The `v0.1.0` run built no installer |
| A DMG from `release.yml` has no updater | The workflow never sets `JOT_UPDATE_*` and uploads only `*.dmg` |

## 2. Goals

There is no telemetry, so each goal is checked by hand with the matrix in §9.

1. Someone who opens the app from the DMG ends up with one running copy, in an
   Applications folder, after one click.
2. Opening the app never appears to do nothing.
3. `install.sh` names every missing requirement, and its fix, before building.
4. No failure or interruption of an install loses the previous copy for good.
5. The app can be removed completely, and recordings are never deleted unless
   the user asks.

## 3. Non-goals

- **A `.pkg` installer.** It would ask for an admin password the app doesn't need.
- **Asking for admin rights.** Without write access to `/Applications`, the app
  goes in `~/Applications`.
- **Moving a copy that runs normally from somewhere else**, such as a build
  folder or `~/Tools`. That was the user's choice.
- **Ejecting or deleting the DMG afterwards.**
- **An uninstall button in the app.** Steps and a script come first.
- **Windows.** Inno Setup already covers this there. Nothing here is a shared
  rule, so no shared vectors change.

## 4. Who it's for

- **DMG user:** "I double-clicked the icon in the disk image. I want it to work
  now, and after I eject the image."
- **Source user:** "I ran one command. If my Mac isn't ready, tell me what to
  fix, all at once."
- **Updating user:** "I downloaded a newer DMG while the app was running."
- **Leaving user:** "I want it gone, but let me decide about my recordings."

## 5. Part A: move to Applications

### A1. Where the app is running from (P0)

A pure type in `JotCore/Sources/Support/InstallLocation.swift`:

```swift
public enum InstallLocation: Equatable, Sendable {
    case applications   // inside /Applications or ~/Applications
    case temporary      // a disk image, or macOS's translocated copy
    case elsewhere      // anywhere else; left alone

    public static func classify(
        bundlePath: String, volumeIsReadOnly: Bool, applicationsFolders: [String]
    ) -> InstallLocation
}
```

Checked in this order:

1. Inside an Applications folder, at any depth → `.applications`. Compare path
   components, not string prefixes: `/ApplicationsOld` is not a match.
2. `AppTranslocation` is a path component, or the volume is read-only →
   `.temporary`.
3. Otherwise → `.elsewhere`.

**Why a path check.** Translocation is when macOS runs a newly downloaded app
from a hidden read-only copy. The macOS SDK ships no public header for
detecting it, and Apple's TN2206 describes it without offering an API. The
read-only check covers the same case if the folder name ever changes.

### A2. What happens at launch (P0)

A pure function in `JotCore/Sources/Support/LaunchPolicy.swift`. `AppDelegate`
collects the facts and carries out the answer. Rows are tried from the top.

| # | This copy | Another copy running | In Applications | Decision |
|---|---|---|---|---|
| 1 | temporary | any | older build | **Offer update** |
| 2 | temporary | the installed one | same or newer build | **Show the running copy**, then quit |
| 3 | temporary | none, or not the installed one | same or newer build | **Open the installed copy**, then quit |
| 4 | temporary | yes, wherever it runs from | no copy of this app | **Show the running copy**, then quit |
| 5 | temporary | none | a different app under the same file name | **Continue**, no offer; the user may still drag it themselves |
| 6 | temporary | none | nothing | **Offer install** |
| 7 | applications | a temporary copy | – | **Take over**: ask it to quit, wait, continue |
| 8 | any other | any | – | **Show the running copy**, then quit |
| 9 | any other | none | – | **Continue** |

- Builds are compared by `CFBundleVersion` as whole numbers. If either can't be
  read, treat them as the same: never replace an app on a guess.
- "In Applications" means the bundle at the app's own file name in
  `/Applications`, then `~/Applications`. A match needs the same bundle id.
- "Another copy running" means the same bundle id, wherever it runs from. Two
  copies must never run together.

**Order in `applicationWillFinishLaunching`:** register the URL handler, decide,
then run the migrations. A copy about to quit must not migrate anything.

**Take over (row 7)** uses a normal quit, so `prepareForTermination` saves a
dictation in progress. Wait up to 5 seconds; quitting is capped at about 3
(2 s of recording grace plus 0.75 s of model release). If the other copy is
still there, show it and quit this one. Never force-quit.

**Show the running copy** opens `whisperjot://settings/general` in that exact
bundle with `NSWorkspace.open(_:withApplicationAt:configuration:)`. A plain URL
open could reach a different copy.

### A3. The offer (P0)

A standard alert, shown before setup or the menu bar icon exist. "Errors are
never modal" still holds: this is a question at launch, with no dictation to
interrupt.

| | Install (row 6) | Update (row 1) |
|---|---|---|
| Title | Move WhisperJot to your Applications folder? | Update WhisperJot to 0.2.0? |
| Body | It's running from a temporary location, so it won't be there after you eject the disk image. | Version 0.1.0 is in your Applications folder. Your settings and History stay as they are. |
| Default button | Move and reopen | Update and reopen |
| Other button | Not now | Not now |

Before showing an update, check whether the running app meets the *installed*
copy's designated requirement. If it doesn't, the body adds:
"macOS will ask for its permissions again, because this copy is signed
differently."

**Not now:**

- For an install, the app continues from where it is and asks again next launch.
- For an update, it opens the installed copy and quits.
- While the location is temporary, "Start at login" is off and disabled in setup
  and Settings, with: "Move WhisperJot to Applications to start it at login."

The app name always comes from `AppIdentity.displayName`.

### A4. Moving (P0)

`AppMover` in JotCore takes its file system, folders and signature check by
injection, so tests run on throwaway folders. It works off the main thread.

1. **Choose the folder.** An update goes where the installed copy is. An install
   goes to `/Applications` if it is writable, else `~/Applications`, created if
   needed.
2. **Copy** to `.<name>.app.installing` beside the destination, after removing
   any leftover of that name.
3. **Verify** that the copy's signature is valid and meets the running app's own
   designated requirement.
4. **Clear the quarantine flag** on the copy. macOS has already checked this app,
   or it wouldn't be running, and step 3 proved the copy is the same app.
   LetsMove, the usual public-domain helper for this, does the same.
5. **Quit the installed copy** if it is running, as in row 7.
6. **Swap** as in B3: old aside, new in; put the old one back if anything fails.
7. **Reopen** with `NSWorkspace.openApplication` and `createsNewApplicationInstance`,
   then quit once it has launched. If the new copy starts first, row 7 handles it.
   If it doesn't launch, put the old copy back.
8. **Delete the old copy** only after the new one has launched.

**If any step fails**, the installed copy is untouched or restored. Reveal the
running app in Finder and say: "WhisperJot couldn't be moved. Drag it to your
Applications folder, then open it from there." The buttons are "Quit" and
"Continue anyway". Log the step and error, never paths containing user names.

Write our own rather than add LetsMove: it uses the deprecated
`AuthorizationExecuteWithPrivileges`, and does not choose between versions.

### A5. Nothing fails silently (P1)

- Add `applicationShouldHandleReopen`: opening the app while it runs shows
  setup if unfinished, otherwise the main window.
- If "Start at login" fails at the end of setup, setup still finishes, and the
  pill says: "Couldn't turn on start at login. Try again in Settings → General."
- While the location is temporary, the menu has "Move to Applications…".

### Acceptance

- [ ] Every row of A2 has a table test, including unreadable build numbers and a
      foreign app at the destination.
- [ ] A failure injected at each step of A4 leaves the installed copy identical
      and removes the staged one.
- [ ] A dictation in progress in the old copy is in History after an update.
- [ ] A build run from Xcode's DerivedData never sees the offer.
- [ ] No admin password is ever requested.

## 6. Part B: `install.sh`

### B1. Check requirements first (P0)

A new `macos/scripts/preflight.sh`, run by `install.sh` before anything else and
usable alone. It changes nothing, collects **every** problem, and exits 1 if
there are any.

| Check | How | Fix it prints |
|---|---|---|
| Apple silicon | `sysctl -n hw.optional.arm64` is 1 (true under Rosetta too) | None: "WhisperJot needs an Apple silicon Mac." Stops here. |
| macOS version | `sw_vers`, against `MACOSX_DEPLOYMENT_TARGET` in `project.yml` | Update in System Settings → General → Software Update |
| Full Xcode selected | `xcodebuild -version` succeeds | If an Xcode is installed: `sudo xcode-select -s <its path>`. If not: install it from the App Store |
| Xcode 27 or later | Major version from the same command | Update Xcode |
| Xcode finished setting up | `xcodebuild -checkFirstLaunchStatus` | `sudo xcodebuild -runFirstLaunch` |
| `xcodegen` | `command -v` | `brew install xcodegen`, plus brew.sh if Homebrew is missing |
| `/Applications` writable | `-w` | Use an admin account |

Example:

```text
✗ This Mac isn't ready to build WhisperJot yet:

  • Xcode is installed but not selected.
      sudo xcode-select -s /Applications/Xcode.app
  • xcodegen is missing.
      brew install xcodegen

Then run this again.
```

It never runs `sudo` or installs anything itself.

### B2. Signing (P0)

- A failed certificate lookup falls through to the existing ad-hoc message
  instead of ending the script.
- After building, test the new app against the installed copy's designated
  requirement (`codesign --verify -R="<requirement>"`). If it fails, say before
  installing: "This copy is signed differently from the installed one. macOS
  will ask for Accessibility again, and may ask for your login password to read
  saved keys." This replaces the current guess based only on ad-hoc signing.

### B3. Safe swap (P0)

1. Copy to `.<name>.app.installing` and verify it with `codesign --verify --strict`.
2. Quit the running copy, as today.
3. Rename the installed app to `.<name>.app.previous`.
4. Rename the new one into place.
5. Open the new copy.
6. Delete `.previous`, once the new copy is running.

- If step 4 or 5 fails, rename `.previous` back and exit 1.
- A `trap` does the same on Ctrl-C.
- At the start, if `.previous` exists and the app doesn't, an earlier run was
  killed between steps 3 and 4: restore it first. If both exist, keep
  `.previous` until step 6 of this run, in case the installed copy never opened.

### B4. Say what changed (P1)

End with the version change: `✓ Updated WhisperJot 0.1.0 (9) → 0.1.0 (10)`.

### Acceptance

- [x] `preflight.sh` with several things missing lists them all in one run.
- [x] With the Command Line Tools selected, the Xcode line appears and no raw
      `xcode-select` error does.
- [x] No certificate, and a certificate whose lookup fails, both reach the ad-hoc
      message.
- [x] Killing the script at any point, then running it again, ends with one
      working copy and no hidden leftovers.

Shell has no test suite here. Checked by hand on 2026-12-25 with stub commands
on `PATH` and a temporary destination (`JOT_INSTALL_DIR`). The kill was tried
while the new copy was opening, and the state between steps 3 and 4 was set up
by hand.

## 7. Part C: uninstall

### C1. What the app leaves behind

| What | Where | Removed by default |
|---|---|---|
| App | `/Applications` or `~/Applications` | Yes |
| Start at login | macOS login items | Yes, by the user first (see C2) |
| Permissions | macOS privacy database | Yes: `tccutil reset All <bundle id>` |
| Settings and Dictionary | `~/Library/Preferences/<bundle id>.plist` | No |
| API keys | Keychain, service `<bundle id>`, one per service | No |
| Recordings, History, GGUF models | `~/Library/Application Support/WhisperJot` | No |
| Parakeet and speech-detection models | `~/Library/Application Support/FluidAudio/Models` | Never by script |

The FluidAudio folder is that library's default, so another app may be using it.
The steps name it and leave it to the user.

### C2. README section (P0)

"Uninstall", after Install, works without the repo:

1. Turn off **Settings → General → Start WhisperJot at login**. Only the app
   can unregister itself.
2. Quit it from the menu bar.
3. Run `tccutil reset All io.github.cyanxxy.whisperjot` while the app is still
   there, because the command looks the app up by its id.
4. Drag the app to the Trash.
5. Optional, and marked **this deletes your recordings and History**: the
   folder, settings and Keychain items from C1.

### C3. `macos/scripts/uninstall.sh` (P1)

- With no options, it does steps 2 to 4 and prints what it kept and where.
- `--delete-data` also handles the "No" rows. It lists them with sizes, requires
  typing `delete`, and moves the folder to the Trash rather than erasing it. In a
  non-interactive shell it refuses.
- The bundle id, Keychain service and folder name are read from the installed
  app's Info.plist. Without a non-empty bundle id it stops: a bare
  `tccutil reset` would clear every app's permissions.

### Acceptance

- [ ] After C2 steps 1 to 4, the app is gone from Applications, Login Items and
      the privacy lists, and reinstalling brings History back.
- [ ] `uninstall.sh` never touches `FluidAudio`.

## 8. Part D: the first downloadable release

Needs decisions and credentials only the owner has (§11). Parts A to C do not
wait for it, but **A should ship in the first public DMG**.

1. **Developer ID certificate with a local key** (P0). `docs/RELEASING.md` has the
   steps. Without it the DMG itself is unsigned.
2. **Sparkle key and permanent feed URL** (P0). A copy shipped without them can
   never update itself.
3. **Refuse a release with no updater** (P0). `release.sh` stops when a notarized
   build has no feed, unless `JOT_ALLOW_NO_UPDATER=1`. That also stops
   `release.yml` from publishing one by accident.
4. **Build the first DMG on the owner's Mac** (P0), then attach it and
   `appcast.xml` to a GitHub release by hand. That costs no Actions minutes and
   keeps the Sparkle key off GitHub.
5. **Version 0.1.1, build 11** (P0). `v0.1.0` is already a tag.
6. **Test one real update** (P0), 0.1.1 to 0.1.2, before sharing the link. It has
   never been run, and the GitHub feed address is a redirect.
7. **README** (P0): lead with the download and keep source second. Say that moving
   from a source build to the DMG means granting permissions again and possibly
   approving Keychain access, because the signature changes.
8. **Homebrew tap** (P1): a cask with `depends_on arch: :arm64`, the macOS
   minimum, `auto_updates true`, `uninstall quit:`, and a `zap` that uses `trash:`
   and leaves out FluidAudio.
9. **CI-built DMGs** (P2). `generate_appcast` can read the key from standard input
   (`--ed-key-file -`), but putting that key on GitHub goes against
   `docs/RELEASING.md` and needs its own decision.

Not a Mac problem, but it affects the same tag: both Windows jobs fail on
`SelectionFollowsFocus` in `TranscriptionPage.xaml` and will fail on the next tag.

## 9. Manual test matrix

Use a notarized DMG **downloaded in a browser**, on a clean account. A DMG copied
locally isn't quarantined and skips translocation.

| # | Do this | Expect |
|---|---|---|
| 1 | Open from the DMG, click Move and reopen | One copy, in `/Applications`; setup starts |
| 2 | Same, then restart the Mac | Starts at login |
| 3 | Open from the DMG, click Not now | Works; Start at login is disabled and says why |
| 4 | After 3, drag to Applications and open that copy | The installed copy takes over |
| 5 | Open a newer DMG while dictating in the installed copy | Offers an update; the dictation is in History |
| 6 | Open the same or an older DMG | The installed copy's Settings appear |
| 7 | Open a DMG over a source build | Update warns about permissions; the menu's fix restores them |
| 8 | Standard (non-admin) account | Goes to `~/Applications`, no password |
| 9 | Disk full during the copy | Old copy intact, clear message |
| 10 | macOS 26 and 27.3, tests 1 and 5 | Same result |

## 10. Assumptions to test first

Primary sources don't settle these. Try each in a small throwaway app **before**
building Part A.

| Assumption | If it's wrong |
|---|---|
| The translocated path contains `AppTranslocation` on macOS 26 and 27 | The read-only check still catches it |
| A copy without the quarantine flag isn't translocated when reopened | Ask the user to drag it in Finder |
| macOS lets the app replace an older copy signed by the same team, and blocks or asks for a different signer | Use the A4 failure message for that case |
| Start at login survives the bundle being replaced | Register again after an update if it was on |
| `tccutil reset All` works for this app while it is installed | Reset `Accessibility`, `PostEvent` and `Microphone` one by one |

## 11. Decisions for the owner

Only Part D is blocked by these.

| Decision | Recommendation |
|---|---|
| How do people download it while the repo is private? | Make the repo public. A separate public repo just for releases also works, but choose before shipping: the feed URL can never change. |
| Should update checks stay off by default? | Yes. It keeps the promise in `docs/PRIVACY.md`. |
| Are the Google-derived colours and fonts fine for a public release? | Settle it first; `docs/RELEASING.md` already lists this. |

## 12. Order of work

Each step is its own commit and leaves the app working.

1. **B1 to B4**, `install.sh`. Self-contained, and helps today.
2. **C2, C3**, uninstall.
3. **§10 tests**, then update this spec with the results.
4. **A1, A2**, the pure rules and their tests, not yet connected.
5. **A3, A4**, the offer and the move, connected in `AppDelegate`.
6. **A5**.
7. **Part D**, once §11 is decided, finishing with the matrix in §9.

Before each commit: `./scripts/test.sh` and `./scripts/build.sh macos`.

## Sources

Read 2026-12-24.

- `SMAppService.h` in the macOS SDK: `register()` errors; it states no location
  requirement. The comment in `DoneScreen` says translocated builds "throw
  routinely".
- [TN2206](https://developer.apple.com/library/archive/technotes/tn2206/_index.html):
  apps opened from a disk image run from a read-only location. This part was read
  through a summary, not word for word.
- [Sparkle documentation](https://sparkle-project.org/documentation/): by default
  it doesn't tell the user when an update can't be done on a read-only or
  translocated copy.
- [`generate_appcast` source](https://github.com/sparkle-project/Sparkle/blob/2.x/generate_appcast/main.swift):
  `--ed-key-file -`. Read on the 2.x branch; confirm against 2.10.1.
- [LetsMove](https://github.com/potionfactory/LetsMove): public domain; prior art.
- [Homebrew Cask Cookbook](https://docs.brew.sh/Cask-Cookbook): `zap` and
  `uninstall` were read through a summary; check them before writing the cask.
