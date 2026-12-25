# AGENTS.md

Instructions for AI coding agents working on WhisperJot (Codex, Claude Code,
Cursor and others). Humans are welcome to read it too.

## The project

WhisperJot is a dictation app: hold the dictation key, speak, let go, and
clean text is inserted at the cursor. It transcribes with the service the user
picks (Gemini, Microsoft MAI-Transcribe-2.5, ElevenLabs, OpenAI, xAI Grok, Meta
Muse, OpenRouter, using the user's own key) or on-device: NVIDIA Parakeet, Apple Speech, or
a GGUF model on transcribe.cpp. It began as a
fork of Jot by Ammaar Reshi (Apache 2.0); keep that credit intact. The macOS app
ships; the Windows app is being built (see `windows/README.md` for its status).

The repository is a monorepo:

- **`macos/`**: the shipping macOS app.
  - **`macos/JotCore/`**: a headless Swift package with all the logic. New
    logic goes here, with tests.
  - **`macos/App/`**: the AppKit/SwiftUI target. It only wires dependencies
    and renders; no business logic.
- **`windows/`**: the Windows app (.NET 10, C#, WinUI 3).
  - **`windows/src/WhisperJot.Core/`**: all the logic, platform-neutral. It
    builds and tests on macOS and Linux too, and `./scripts/test.sh windows`
    on the Mac keeps it that way: no Win32, WinRT or P/Invoke here.
  - **`windows/src/WhisperJot.Platform.Windows/`**: the Win32 side (keyboard
    hook, WASAPI capture, insertion, Credential Manager) and the composition
    root. It only talks to Windows; behaviour belongs in Core.
  - **`windows/src/WhisperJot.Headless/`**: the full pipeline with no UI.
- **`shared/`**: what both apps read. `shared/vectors/` holds language-neutral
  test fixtures; `shared/eval/` the hand-authored cleanup eval corpus (what good
  cleanup should look like, as opposed to what the code currently does — see
  `shared/eval/README.md`); `shared/identity.json` the app's name, ids and links.
- **Identity:** the app's name, bundle id, data folder, secret-store service,
  URL scheme, icon and links come from `macos/project.yml` → Info.plist on macOS
  and `shared/identity.json` on Windows (a test keeps the two equal), read
  through `AppIdentity`. Never hardcode "Jot" or "WhisperJot" in UI code.

## Build and test

```bash
./scripts/test.sh            # every suite this machine can run; must pass before any commit
./scripts/test.sh macos      # swift test on JotCore
./scripts/test.sh windows    # WhisperJot.Core tests, plus a build of the Windows projects
./scripts/build.sh macos     # xcodegen + Debug build (ad-hoc signed)
./scripts/build.sh windows   # dotnet build of windows/WhisperJot.slnx
```

**macOS** needs an Apple silicon Mac on macOS 26+, Xcode 27+ and `xcodegen`.
The app is built arm64 only, deliberately — `ARCHS` in `macos/project.yml` says
why — so there is no Intel slice to keep working. The `.xcodeproj` is
generated from `macos/project.yml`; never edit or commit it. Tests are XCTest
in `macos/JotCore/Tests/JotCoreTests`
(`swift test --package-path macos/JotCore --filter TranscriptionEngineTests`).
`EndToEndDictationTests` drives whole dictations through the shipping code
with only the microphone and the server scripted; a bug that lost or changed
words gets its test there. `JOT_E2E=1` adds the real models
(`JOT_E2E=1 GEMINI_API_KEY=… ./macos/scripts/test.sh --filter EndToEndDictationTests`),
and `JOT_E2E_CAF=/path/to/audio.caf` replays one saved recording.
`./macos/scripts/install.sh` installs a Release build.
The GGUF engine (`macos/scripts/build-transcribe.sh`) is optional and pinned to
one transcribe.cpp commit, the same on both platforms
(`windows/scripts/build-transcribe.ps1`). Moving the pin means rebuilding it:
`install.sh` does, `release.sh` refuses a stale one, the others only say so.

**Windows** needs the .NET 10 SDK. It ships for Windows 10 1809 (build 17763)
and newer on both x64 and Arm64, so a change must neither raise that floor nor
assume an architecture; `windows/Directory.Build.props` holds both. Core and
its tests build anywhere; the platform projects build anywhere and run only on
Windows; the WinUI app and Native AOT publishing need Windows. Tests are xUnit v3 in
`windows/tests/WhisperJot.Core.Tests`
(`dotnet test --project tests/WhisperJot.Core.Tests --filter-class "*HotkeyRouterTests"`
from `windows/`).

Add or update tests with every change to either core. Run the suites and a
build before saying work is done, and report failures honestly.

Nothing runs in CI on a push or a pull request, so the suites and the build
above are the only check a change gets. The repo is on GitHub Free ($12 of
Actions compute a month, macOS at $0.062 a minute billed per whole
job-minute), and a push that ran everything cost about $0.50.

- `.github/workflows/macos.yml` runs the JotCore tests and the app build on a
  clean runner when started by hand (`gh workflow run macOS`, about $0.25).
  The runner's Xcode can be older than yours: code that compiles here can
  fail there.
- `.github/workflows/release.yml` runs automatically on `v*` tags (and by hand
  via `gh workflow run Release`) to build the macOS `.dmg` and Windows x64/Arm64
  `.exe` installers and attach them to the GitHub Release (see `docs/RELEASING.md`).
- The per-push Windows CI workflow was removed on 2026-11-20 because the budget
  could not carry it (`git show 4669978:.github/workflows/windows.yml`), so
  changes under `windows/` outside Core are only compiled on Windows locally or
  when `release.yml` runs.

Do not add a trigger, a job or a matrix leg without the owner's say-so.

## Shared vectors: one behaviour, two implementations

The Swift code is the oracle. A rule both apps implement (the session state
machine, the hotkey grammar, the validation gate, error mapping, request
shapes, the Dictionary) is pinned by a JSON file in `shared/vectors/` that the
Swift suite generates and checks and the C# suite replays. To change such a
rule: change the Swift, regenerate with
`JOT_WRITE_VECTORS=1 swift test --package-path macos/JotCore --filter SharedVector`,
port the change to C#, and commit all three together.

## Always check the docs online

APIs, models and SDKs change often, and memory goes stale. Before writing or
changing code that talks to an external API, framework or dependency:

1. **Read the current official documentation**: the vendor's API reference,
   Apple's developer docs, or the dependency's source and release notes at the
   pinned version. Don't rely on memory or old examples. READMEs drift, so
   prefer the source.
2. **Confirm the details**: endpoint, auth header, request fields, response
   shape, error codes, limits and model names.
3. **Record what you checked**: in a short comment, name the doc and the date,
   as the existing engines do ("from the speech-to-text guide as of
   2026-10-18").
4. **Pin the documented shape with a test**, so drift fails in CI rather than
   on a user's dictation.
5. **If the docs and the code disagree**, or the docs are unclear, say so
   instead of guessing.

## Clean, maintainable code

- **Match the surrounding code**: its naming, structure, comment density and
  idioms. Read the neighbouring files first.
- **Small, focused types and functions.** One reason to change per type.
  Prefer pure functions and value types; inject dependencies (the coordinator
  takes closures and protocols, and `Stub*` types exist for tests).
- **Clear names over comments.** Comments explain *why* (a constraint, a
  vendor quirk, a bug it prevents), never restate *what* the code does.
- **No duplication.** Reuse the shared pieces before adding new ones:
  `TranscriptionEngine` / `EngineTranscriptionService` for a service,
  `LiveDialect` for streaming, `ProviderServices` for wiring, `KeychainStore`
  for secrets, `SettingsStore` for settings. On Windows the same names exist in
  C# (`ITranscriptionEngine`, `ISecretStore`, `SettingsStore`), with
  `WhisperJotServices` as the composition root.
- **Handle errors explicitly.** Map failures to `TranscriptionError` /
  `DictationFailure`. No force-unwraps or `try!` outside tests. No silent
  `catch {}`.
- **No dead code, no speculative abstractions, no unrelated refactors** in the
  same change. Leave the code simpler than you found it.
- **Concurrency:** use actors or `@MainActor`, never ad-hoc locking. Don't add
  `@unchecked Sendable` to new types.
- **Logging:** use the `Log.<category>` loggers, never `print`. Transcript
  text and keys are always logged `privacy: .private`, or not at all.
- **UI:** every value comes from `macos/App/Sources/DesignSystem/DesignTokens.swift`
  and `MotionTokens.swift`. Add a token before using a new number or color.

### C# (windows/)

- The build treats warnings as errors with every .NET analyzer on
  (`AnalysisLevel` `latest-all`); keep it warning-free rather than
  suppressing. A suppression goes on the narrowest scope with a
  `Justification`. The rules that are off say why in `windows/.editorconfig`.
- Events are `EventHandler<T>` with a named `EventArgs`. Never leave a task
  that can fault unobserved: fire-and-forget work catches, logs and reaches a
  terminal state.
- Everything must stay Native-AOT compatible: System.Text.Json source
  generation, `[LoggerMessage]` logging, no reflection-based serializers or
  mocking libraries, CsWin32 (`LibraryImport` / `GeneratedComInterface`) for
  Win32 and COM, never `[ComImport]`. Check `IsAotCompatible` before adding a
  package.
- Time comes from an injected `TimeProvider` and tests use `FakeTimeProvider`;
  nothing sleeps on the real clock in a test.
- The session coordinator runs on one owner `SynchronizationContext` (the UI
  thread in the app), the C# counterpart of `@MainActor`. Other threads post to
  it; nothing locks.
- Every async method takes a `CancellationToken`.

## Project invariants

- **Never lose words.** Audio is on disk before any network call; every failure
  writes a terminal status; errors are never modal; nothing is silently
  discarded. See `docs/design/product-reliability.md`.
- **Privacy.** No telemetry, analytics or phone-home. The only network hosts
  are the transcription service the user picked, Gemini for optional tone
  matching, and `huggingface.co` for a user-started on-device model download
  (Parakeet, its word-spotting model, or a GGUF model). Apple Speech downloads
  nothing: macOS fetches its own language assets. A release built with an
  update feed can also fetch that feed, only once the user switches update
  checks on (`UpdateFeed`, `docs/RELEASING.md`); a build from source has no
  updater. A new
  host must be added to `docs/PRIVACY.md` and `ProviderServices`. No secrets in
  code, fixtures or CI.
- **Secrets.** Keys live only in the OS secret store: the Keychain via
  `KeychainStore` on macOS, Credential Manager via `ISecretStore` on Windows.
  Unsigned macOS builds must never raise the Keychain password dialog.
- **Cleanroom.** GPL dictation apps may be studied for behaviour, never copied.
- **Licences.** Keep the existing copyright headers and the Jot / NVIDIA /
  FluidAudio credits. Check the licence of any new dependency or model
  (Apache, MIT and CC-BY are fine) and add it to `THIRD_PARTY_NOTICES.md`.

## Adding a transcription service

1. Read the vendor's current API docs (see above).
2. Add a case to `SettingsStore.TranscriptionProvider` and a
   `KeychainStore.Account`. Account raw values never change once shipped.
3. Write an engine in `macos/JotCore/Sources/TranscriptionClient/Engines/` that
   conforms to `TranscriptionEngine`, with tests that pin the request shape.
   Port it to `windows/src/WhisperJot.Core/Transcription/` against
   `ITranscriptionEngine`, pinned by a shared vector.
4. Wire it in `ProviderServices`: the service, key validation, and the live
   session if it has one.
5. Give it a symbol, tint and key page in Settings, and list its host in
   `docs/PRIVACY.md` and the README.

## Git

- **Commits:** small and focused, with a message that says *why*. Don't commit
  generated files, `.build/`, `bin/`, `obj/` or local agent files.
- **Pushing:** never push, force-push or rewrite published history unless
  asked.
- **The `main` branch** is the WhisperJot app. The Jot base it came from stays
  credited in the README and About.
