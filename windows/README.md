# WhisperJot for Windows

The Windows version of WhisperJot: hold the dictation key, speak, let go, and
clean text lands at the cursor. It is a port of the macOS app, not a rewrite:
the same session rules, hotkey grammar, failure handling and prompts, checked
against the macOS implementation by shared test vectors.

## Install

On the [Releases page](https://github.com/cyanxxy/whisperjot/releases), choose
the **x64** setup executable for Intel and AMD PCs or **Arm64** for Windows
on Arm. The installer includes the runtime and installs for your account.
Unsigned builds may trigger a Windows SmartScreen warning. Compare the
installer's SHA-256 hash with the release checksums before running it.

Open **Settings → Transcription** from the tray, choose a local model or
enter a cloud service key, then hold **Right Ctrl** in a text field to dictate.

The Windows release workflow checks installation, protocol registration
and removal. On Mac, `./scripts/test.sh windows` tests Core and builds the
portable projects. Interactive WinUI testing requires Windows.

| Piece | State |
|---|---|
| Core: session state machine, coordinator, hotkey grammar and router | Done, vector-checked against macOS |
| Core: Gemini, OpenAI, Microsoft, ElevenLabs, xAI, Meta and OpenRouter transcription, tone pass, validation gate, Dictionary | Done, vector-checked |
| Core: History index, retry queue, crash recovery, retention, settings | Automatic retries respect the recorded destination. Manual Retry uses the current selection. |
| Core: insertion ladder and clipboard restore | Done |
| Core: learning Dictionary words from fixes made in History (diff, evidence, undo) | Done, vector-checked |
| Platform: keyboard hook, WASAPI capture, typing/paste, clipboard, UI Automation focus check, Credential Manager, network status | Written, compiles |
| Headless harness (`whisperjot-headless`) | Written, compiles |
| WinUI 3 app: tray icon, pill, and one window with the macOS app's sections: History (by day, with totals; fix, copy, retry, delete; a fix teaches the Dictionary, with undo), Dictionary, General, Dictation, Transcription (a card per service), Privacy & storage, Advanced, About | Windows release build |
| Earcons, start at sign-in | Written |
| Guided first-run setup, a signed package | Next |
| FLAC uploads to Gemini (10-minute recordings, as on macOS) | Done, checked bit-exact against ffmpeg |
| Models on this PC, on transcribe.cpp (Vulkan on x64, CPU on Arm64): Parakeet v3, Ultra and Unified English, Whisper, Qwen3-ASR, Cohere, SenseVoice, Granite, GigaAM, NB-Whisper, KB-Whisper, ivrit.ai, and the user's own GGUF files; recommended by language; pinned, resumable downloads | Written; its Core half tested |
| Choosing GPU or CPU, remembering a GPU that failed or is slower than the CPU, giving the memory back when idle | Written; its Core half tested |
| Dropping recordings with no speech (Silero VAD), for cloud and local services alike | Written; its Core half tested |
| Live streaming (Gemini, Microsoft, xAI, local models) | Later |
| Learning from fixes made in other apps (macOS re-reads the field; here UI Automation), a spell-checker lexicon for ordinary words | Later |

## What it runs on

**Windows 10 version 1809 (build 17763) or newer, including every Windows 11,
on x64 and Arm64.** Nothing older, and no 32-bit x86.

Those are not numbers we picked. 1809 is the oldest Windows client the
[Windows App SDK supports](https://learn.microsoft.com/windows/apps/windows-app-sdk/support),
and [.NET 10 supports it](https://learn.microsoft.com/dotnet/core/install/windows)
too, so it is the floor here as well; `WindowsMinVersion` in
[`Directory.Build.props`](Directory.Build.props) states it, which turns the
promise into a build error (CA1416) the moment the code calls something
newer. x86 is left out because nothing ships on it and it is a third struct
layout for CsWin32 to get right, not because .NET dropped it.

Arm64 is compiled for Arm. Windows on Arm would run the x64 build under
emulation, but an app that holds a low-level keyboard hook, encodes audio and
decodes speech on-device should not pay for translation to do it.

## Stack

- **C# 14 on .NET 10 (LTS)**, published with **Native AOT**: fast start, no
  runtime to install.
- **WinUI 3** from the Windows App SDK 2.7 for the UI, referencing only the
  components the app uses (WinUI, Foundation, InteractiveExperiences), framework-dependent.
- **CsWin32** for Win32 and COM interop (`LibraryImport`, `GeneratedComInterface`):
  the AOT-safe way; nothing uses `[ComImport]`.
- **Microsoft.Data.Sqlite** for the History index, **System.Text.Json** with
  source generation for every file and request, **xUnit v3** for tests.

## Code standards

The code follows Microsoft's .NET guidance, and the build enforces it: every
.NET analyzer is on (`AnalysisLevel` `latest-all`) and warnings are errors.
In practice:

- **Framework Design Guidelines**: events are `EventHandler<T>` with named
  `EventArgs`, `Dispose` is idempotent, and nothing that can throw is left on
  an unawaited task. Every fire-and-forget path ends in a logged, terminal
  state.
- **Async**: no blocking on the UI thread. The microphone opens
  asynchronously, clipboard retries await, and History queries run on the
  thread pool. `ConfigureAwait(false)` is used where code is context-free
  (Transcription, History), never where the owner thread keeps state safe
  (the coordinator, the insertion ladder).
- **Exceptions**: specific types are caught. The few catch-alls are fault
  boundaries (OS callbacks that must not throw, the never-lose-words paths),
  each suppressed in place with its reason.
- **Native AOT and trimming**: source-generated JSON and logging, CsWin32
  interop, no reflection.
- **WinUI**: single-instancing per the Windows App SDK guide (the redirect
  happens in `Program.Main`, before XAML starts), and only the Windows App SDK
  components the app uses.

The few rules that are off say why in [`.editorconfig`](.editorconfig).

## Layout

```
windows/
  WhisperJot.slnx
  Directory.Build.props        shared settings: warnings as errors, analyzers, Windows SDK version
  Directory.Packages.props     every package version, once
  global.json                  SDK pin, Microsoft.Testing.Platform runner
  src/
    WhisperJot.Core/           all behaviour; net10.0, no Windows dependency, builds and tests anywhere
    WhisperJot.Platform.Windows/   Win32: hook, capture, insertion, secrets, folders; composition root
    WhisperJot.Headless/       the whole pipeline with no UI
    WhisperJot.App/            the WinUI 3 app: tray, pill, Settings, History (Windows-only build)
  tests/
    WhisperJot.Core.Tests/     xUnit v3; replays ../shared/vectors
```

`WhisperJot.Core` holds everything that decides behaviour, so it can be tested
on any OS (`./scripts/test.sh windows` runs it on a Mac). The platform
project only talks to Windows. The dependency direction is
App → Platform.Windows → Core.

## Build, test, run

```bash
dotnet build WhisperJot.Portable.slnf                 # any OS: everything but the WinUI app
dotnet build WhisperJot.slnx                          # Windows: everything
dotnet test --project tests/WhisperJot.Core.Tests     # any OS
dotnet test --project tests/WhisperJot.Core.Tests --filter-class "*HotkeyRouterTests"
```

On Windows, once per PC and then for every build:

```powershell
powershell -ExecutionPolicy Bypass -File ./scripts/setup.ps1        # .NET, CMake, C++ tools, and the Vulkan SDK (x64), if missing
powershell -ExecutionPolicy Bypass -File ./scripts/build.ps1 -Run   # the on-device engine if it is not built yet, then the app
powershell -ExecutionPolicy Bypass -File ./scripts/release.ps1      # installable Inno Setup .exe in artifacts/release/ (needs Inno Setup 6)
```

The engine is transcribe.cpp, whose releases have no Windows build for Arm64, so
`build.ps1` compiles it (with Vulkan on x64) and the DLLs go beside the app. It
compiles it again when the pinned revision moves. The
app project refuses to build without it, because an app that lacks it looks the
same and quietly has no local models: `-CpuOnly` asks for an engine without
Vulkan, and `-p:AllowNoLocalEngine=true` for an app without one.

The pipeline without any UI:

```powershell
dotnet run --project src/WhisperJot.Headless -- key gemini   # saves the key in Credential Manager
dotnet run --project src/WhisperJot.Headless                 # hold Right Ctrl, speak, release
dotnet run --project src/WhisperJot.Headless -- local        # the models that run on this PC
dotnet run --project src/WhisperJot.Headless -- local whisper_large_v3_turbo   # download one, then dictate with it
dotnet publish src/WhisperJot.Headless -r win-x64 -c Release # Native AOT
```

For Arm64, name it: `-p:Platform=ARM64` for a build, `-r win-arm64` for a
publish. A solution build with no `-p:Platform` builds the app for x64, which
is what `dotnet build WhisperJot.slnx` above does.

```bash
dotnet build WhisperJot.slnx -c Release -p:Platform=ARM64
dotnet publish src/WhisperJot.Headless -r win-arm64 -c Release
```

Cross-compiling Arm64 from an x64 PC (or the reverse) needs the matching
"C++ ARM64/ARM64EC build tools" component in the Visual Studio installer;
Native AOT links with it. Without it, build on the machine's own
architecture.

## Decisions worth knowing

- **The dictation key** is Right Ctrl by default (Right Alt is the other
  choice). Windows reports no `fn` event. The key always passes through to the
  app you are in, so Right-Ctrl shortcuts keep working; a chord in the first
  second cancels the dictation silently, as on macOS. The Copilot key is not
  offered: Windows sends it as Win+Shift+F23, and the Win release opens Start.
- **Cloud and local are one list of choices.** A key and a downloaded model can
  both be there; choosing another is one click, and nothing substitutes one for
  the other: a chosen model that is gone waits, it does not upload.
- **Which model for which language** is
  [Hex](https://github.com/anomalyco/hex)'s measured table (`LocalModelAdvice`,
  MIT).
- **Automatic means the faster one.** A discrete GPU is used before an
  integrated one. An integrated one that takes over 300 ms on a second and a
  half of silence is timed against the CPU once, and the winner is remembered
  until the app updates or the user picks GPU (`GpuHealth`).
- **Parakeet is a GGUF on transcribe.cpp, not Core ML.** FluidAudio, which the
  macOS app uses, has no Windows build. The same NVIDIA weights as GGUF run on
  the library the GGUF models already use, which is how
  [Hex](https://github.com/anomalyco/hex) runs Parakeet on Windows: Vulkan on
  x64 with every CPU tier as the fallback, CPU on Arm64. A Vulkan driver crash
  cannot be caught, so `GpuGuard` remembers one and the next launch never
  opens the Vulkan module. Overlays and screen recorders are the usual cause,
  so the runtime starts with `VK_LOADER_LAYERS_DISABLE=~implicit~`
  (`VulkanLayers`); set that variable yourself, to anything, to decide which
  layers load. A recording made before the download waits in
  History and is transcribed when the download finishes.
- **The recording master is raw PCM** (`audio.pcm`, 16 kHz mono 16-bit, no
  header), written unbuffered. A crash leaves a valid file whose duration is its
  size; a WAV or CAF header would claim it was empty.
- **Uploads.** Gemini receives lossless FLAC. If the recording is too
  large for one inline request, the app splits it near a quiet midpoint.
  The original PCM recording stays intact. If only the first part succeeds,
  History marks the transcript as partial. Microsoft, ElevenLabs, xAI and
  OpenAI also receive FLAC. Meta receives WAV. OpenRouter receives FLAC
  for Google models and WAV for other models.
- **Retries.** A new recording remembers its provider and, where applicable,
  its OpenRouter model or a fingerprint of its Gemini gateway or Azure
  resource. Switching destinations leaves that recording waiting. Press
  **Retry** to use the current choice for one recording. The
  [privacy guide](../docs/PRIVACY.md#on-windows) explains when an automatic
  retry can also send text to Gemini for optional tone matching.
- **Insertion.** The text goes where the cursor is when the words are ready,
  even if you switched apps while it transcribed (unlike macOS, which then
  offers "press ⌘V"). Where keys will land is asked of the window manager
  (`GetGUIThreadInfo`), not UI Automation, which Chromium and Electron apps
  answer too slowly; UI Automation only checks for password fields. Short
  single-line text is typed with `SendInput` and leaves the clipboard alone;
  longer text is pasted, and typed (line breaks as Shift+Enter, never a send)
  when the clipboard is busy and the app accepts typing. An open menu gets a
  moment to close first. If focus moves between batches, typing stops. The
  full transcript stays in History. A copy notice requires a successful write.
- **The coordinator** runs on one owner `SynchronizationContext` (the UI
  thread), as the macOS one runs on `@MainActor`. Audio and hook threads post to
  it; nothing locks.
- **One instance.** A second launch (the Start menu, a `whisperjot://` link) is
  handed to the running app before any XAML starts, so it never installs a
  second keyboard hook. `whisperjot://history` and `whisperjot://dictionary`
  open those pages, `whisperjot://settings/NAME` a settings page, and a plain
  launch the window where it was.
- **The pill** appears on the monitor of the window you are typing in when the
  dictation starts, sized for that monitor's DPI, and stays there. The window
  itself springs between sizes (`Spring` in Core, the macOS app's own tokens),
  bottom-centred, so it grows out of the resting bar; what is inside animates
  on the compositor (`Motion.cs`). With Windows animations off, nothing moves.
- **The UI is Windows' own**: theme resources for surfaces, text and corner
  radii, and the built-in transitions. `Themes/Tokens.xaml` holds only what is
  the app's, and lists update row by row (`RowSync`) so they can animate.
- **The keyboard hook** runs on its own message-loop thread and answers in
  microseconds. Windows removes a hook that answers too slowly, without telling
  anyone, so it is also reinstalled every 30 seconds and resynced with the key's
  real state.
- **Elevated windows.** A keyboard hook in a normal (medium-integrity) process
  does not see keys while an elevated window has focus, so dictation cannot
  start into an app running as administrator. If one is in front when the words
  are ready, they go to the clipboard, because Windows drops input sent to it.
- **Password fields** are checked through UI Automation while the microphone
  starts. A confirmed password field cancels capture and discards its audio.
  If the app cannot determine the field type within the time limit, dictation
  continues. The app checks again before delivery.
