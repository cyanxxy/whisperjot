# AGENTS.md

Instructions for AI coding agents working on WhisperJot (Codex, Claude Code,
Cursor and others). Humans are welcome to read it too.

## The project

WhisperJot is a macOS menu-bar dictation app: hold `fn`, speak, let go, and
clean text is inserted at the cursor. It transcribes with the service the user
picks (Gemini, Microsoft MAI-Transcribe-2, ElevenLabs, OpenAI, xAI Grok, Meta
Muse, using the user's own key) or with NVIDIA Parakeet on-device. It began as a
fork of Jot by Ammaar Reshi (Apache 2.0); keep that credit intact.

- **`JotCore/`**: a headless Swift package with all the logic. New logic goes
  here, with tests.
- **`App/`**: the AppKit/SwiftUI target. It only wires dependencies and
  renders; no business logic.
- **Identity:** the app's name, bundle id, data folder, Keychain service, URL
  scheme, icon and links come from `project.yml` → Info.plist, read through
  `AppIdentity`. Never hardcode "Jot" or "WhisperJot" in UI code.

## Build and test

Needs macOS 27+, Xcode 27+ and `xcodegen`. The `.xcodeproj` is generated from
`project.yml`; never edit or commit it.

```bash
./scripts/build.sh     # xcodegen + Debug build (ad-hoc signed)
./scripts/test.sh      # swift test on JotCore; must pass before any commit
./scripts/install.sh   # Release build, team-signed if a certificate exists, into /Applications
swift test --package-path JotCore --filter TranscriptionEngineTests   # one class
```

Tests are XCTest in `JotCore/Tests/JotCoreTests`. Add or update tests with every
change to `JotCore`. Run the full suite and a build before saying work is done,
and report failures honestly.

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
  for secrets, `SettingsStore` for settings.
- **Handle errors explicitly.** Map failures to `TranscriptionError` /
  `DictationFailure`. No force-unwraps or `try!` outside tests. No silent
  `catch {}`.
- **No dead code, no speculative abstractions, no unrelated refactors** in the
  same change. Leave the code simpler than you found it.
- **Concurrency:** use actors or `@MainActor`, never ad-hoc locking. Don't add
  `@unchecked Sendable` to new types.
- **Logging:** use the `Log.<category>` loggers, never `print`. Transcript
  text and keys are always logged `privacy: .private`, or not at all.
- **UI:** every value comes from `App/Sources/DesignSystem/DesignTokens.swift`
  and `MotionTokens.swift`. Add a token before using a new number or color.

## Project invariants

- **Never lose words.** Audio is on disk before any network call; every failure
  writes a terminal status; errors are never modal; nothing is silently
  discarded. See `docs/design/product-reliability.md`.
- **Privacy.** No telemetry, analytics or phone-home. The only network hosts
  are the transcription service the user picked, Gemini for optional tone
  matching, and `huggingface.co` for a user-started Parakeet download. A new
  host must be added to `docs/PRIVACY.md` and `ProviderServices`. No secrets in
  code, fixtures or CI.
- **Keychain.** Keys live only in the Keychain via `KeychainStore`. Unsigned
  builds must never raise the Keychain password dialog.
- **Cleanroom.** GPL dictation apps may be studied for behaviour, never copied.
- **Licences.** Keep the existing copyright headers and the Jot / NVIDIA /
  FluidAudio credits. Check the licence of any new dependency or model
  (Apache, MIT and CC-BY are fine) and add it to `THIRD_PARTY_NOTICES.md`.

## Adding a transcription service

1. Read the vendor's current API docs (see above).
2. Add a case to `SettingsStore.TranscriptionProvider` and a
   `KeychainStore.Account`. Account raw values never change once shipped.
3. Write an engine in `JotCore/Sources/TranscriptionClient/Engines/` that
   conforms to `TranscriptionEngine`, with tests that pin the request shape.
4. Wire it in `ProviderServices`: the service, key validation, and the live
   session if it has one.
5. Give it a symbol, tint and key page in Settings, and list its host in
   `docs/PRIVACY.md` and the README.

## Git

- **Commits:** small and focused, with a message that says *why*. Don't commit
  generated files, `.build/` or local agent files.
- **Pushing:** never push, force-push or rewrite published history unless
  asked.
- **The `main` branch** is the WhisperJot app. The Jot base it came from stays
  credited in the README and About.
