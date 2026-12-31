# Third-party notices

## Fonts

### Google Sans Flex
- File: `macos/App/Resources/Fonts/GoogleSansFlex/GoogleSansFlex-Regular.ttf` (variable font)
- Copyright: Google LLC / Font Bureau (David Berlow)
- License: SIL Open Font License 1.1 — see `macos/App/Resources/Fonts/GoogleSansFlex/OFL-GoogleSansFlex.txt`
- Source: served via Google Fonts (fonts.google.com/specimen/Google+Sans+Flex); binary
  pinned in-repo. The font is used unmodified (the OFL Reserved Font Name clause
  requires renaming if modified).

### Google Sans Code
- File: `macos/App/Resources/Fonts/GoogleSansCode/GoogleSansCode-VF.ttf` (variable font, v7.001)
- Copyright: Google LLC
- License: SIL Open Font License 1.1 — see `macos/App/Resources/Fonts/GoogleSansCode/OFL-GoogleSansCode.txt`
- Source: github.com/googlefonts/googlesans-code (release v7.001), unmodified.

## Sounds

None — no third-party audio ships in this app. The earcons are original works,
synthesized from scratch by `macos/scripts/generate-earcons.py` (sine fundamentals plus
soft harmonics; no samples, no recorded material) and covered by this
repository's Apache 2.0 license. See `macos/App/Resources/Sounds/ATTRIBUTION.md`.

## Swift packages

| Package | License |
|---|---|
| [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) (sindresorhus) | MIT |
| [Sauce](https://github.com/Clipy/Sauce) (Clipy) | MIT |
| [GRDB.swift](https://github.com/groue/GRDB.swift) (Gwendal Roué) | MIT |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) (FluidInference) | Apache 2.0 |
| [Sparkle](https://github.com/sparkle-project/Sparkle) (the Sparkle Project) | MIT |

Sparkle is the updater, and is only ever started in a release built with an
update feed (`docs/RELEASING.md`, "Updates"). Its own `LICENSE` lists the code
it bundles: bsdiff and bspatch (Colin Percival, BSD 2-clause), sais-lite (Yuta
Mori, MIT), a portable Ed25519 implementation (Orson Peters, zlib) and
`SUSignatureVerifier.m` (Mark Hamlin, BSD 2-clause).

## .NET packages (Windows app)

Shipped in the app:

| Package | License |
|---|---|
| [Microsoft.Extensions.Logging.Abstractions](https://github.com/dotnet/runtime) (.NET Foundation) | MIT |
| [Microsoft.Data.Sqlite](https://github.com/dotnet/efcore) (.NET Foundation) | MIT |
| [SQLitePCLRaw](https://github.com/ericsink/SQLitePCL.raw) (Eric Sink), bundling SQLite | Apache 2.0 (SQLite itself is public domain) |
| Microsoft.Windows.SDK.NET.Ref (the Windows Runtime projection) | MIT |
| [Windows App SDK](https://github.com/microsoft/WindowsAppSDK) components: WinUI, Foundation, InteractiveExperiences, Base, Runtime | Microsoft Software License Terms (Windows App SDK), which permit redistribution with an app |
| [Microsoft.Web.WebView2](https://www.nuget.org/packages/Microsoft.Web.WebView2) (a WinUI dependency; the app shows no web content) | BSD 3-Clause |

Native, shipped beside the Windows app when built with
`windows/scripts/build-transcribe.ps1`:

| Component | License |
|---|---|
| [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp), including its vendored [ggml](https://github.com/ggml-org/ggml) | MIT |
| Microsoft Visual C++ runtime (`msvcp140.dll`, `vcruntime140.dll` and siblings), deployed app-locally | Microsoft Visual Studio redistributable terms |

Build and test only, not shipped:

| Package | License |
|---|---|
| [Microsoft.Windows.CsWin32](https://github.com/microsoft/CsWin32) (source generator) | MIT |
| Microsoft.Windows.SDK.BuildTools.MSIX (MSIX packaging) | Microsoft Software License Terms (Windows SDK) |
| [xUnit.net v3](https://github.com/xunit/xunit) | Apache 2.0 |
| [Microsoft.Extensions.TimeProvider.Testing](https://github.com/dotnet/extensions) | MIT |

## Formal verification

The verification scripts use [Z3 4.16.0](https://github.com/Z3Prover/z3/tree/z3-4.16.0)
through the Python package `z3-solver==4.16.0.0`
([MIT license](https://github.com/Z3Prover/z3/blob/z3-4.16.0/LICENSE.txt),
copyright Microsoft Corporation). Neither app includes Z3.

The dictation session and macOS pill proofs use [Lean 4.37.1](https://github.com/leanprover/lean4/tree/v4.37.1)
([Apache License 2.0](https://github.com/leanprover/lean4/blob/v4.37.1/LICENSE)).
Lean is a verification tool only. Neither app bundles it.

## On-device models

Not bundled: downloaded from Hugging Face only when the user clicks Download in
Settings or setup, and stored in `~/Library/Application Support/FluidAudio`.

| Model | Origin | License |
|---|---|---|
| [Parakeet TDT 0.6B v3 (Core ML)](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) | NVIDIA `nvidia/parakeet-tdt-0.6b-v3`, converted by FluidInference | CC-BY-4.0 |
| [Parakeet Ultra (Core ML)](https://huggingface.co/FluidInference/parakeet-ultra-coreml) | Moondream's post-training of Parakeet v3 | CC-BY-4.0 |
| [Parakeet CTC 110M word spotting (Core ML)](https://huggingface.co/FluidInference/parakeet-ctc-110m-coreml) | NVIDIA Parakeet TDT-CTC 110M, converted by FluidInference | CC-BY-4.0 |
| [Silero VAD v6.2.1 (Core ML)](https://huggingface.co/FluidInference/silero-vad-coreml) | Silero Team, converted by FluidAudio | MIT |

On Windows, models are downloaded the same way (only on Download in Settings)
into the app's data folder, `Models\GGUF`:

| Model | Origin | License |
|---|---|---|
| [Parakeet TDT 0.6B v3 (GGUF, Q8_0)](https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v3-gguf) | NVIDIA `nvidia/parakeet-tdt-0.6b-v3`, converted by handy-computer | CC-BY-4.0 |
| [Parakeet Ultra (GGUF, Q8_0)](https://huggingface.co/handy-computer/parakeet-ultra-gguf) | Moondream's post-training of Parakeet v3, converted by handy-computer | CC-BY-4.0 |
| [Parakeet Unified English 0.6B (GGUF, Q8_0)](https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf) | NVIDIA `nvidia/parakeet-unified-en-0.6b`, converted by handy-computer. Licensed by NVIDIA Corporation under the NVIDIA Open Model License | [NVIDIA Open Model License](https://www.nvidia.com/en-us/agreements/enterprise-software/nvidia-open-model-license/) |
| [Cohere Transcribe 03-2026 (GGUF, Q8_0)](https://huggingface.co/handy-computer/cohere-transcribe-03-2026-gguf) | Cohere, converted by handy-computer | Apache-2.0 |
| [KB-Whisper Medium (Q5_0)](https://huggingface.co/KBLab/kb-whisper-medium) | National Library of Sweden (KBLab) | Apache-2.0 |
| [Silero VAD v6.2 (GGUF)](https://huggingface.co/handy-computer/silero-vad-v6.2-gguf) | Silero Team, converted by handy-computer | MIT |
| The GGUF models of both apps (Whisper, Qwen3-ASR, SenseVoice, Granite, GigaAM, NB-Whisper, ivrit.ai) | named with their licences in `GgufCatalog` | MIT or Apache-2.0 |

The table of which model suits which language, the GPU-health rules and the
speech detector's thresholds follow [Hex](https://github.com/anomalyco/hex)
(MIT, Copyright (c) 2026 Christopher Langton).

## Telegram TinyASR on macOS

The [TinyASR runtime](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84)
and [INT4 language packs](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239)
use the Apache License 2.0. The optional download includes [Silero VAD](https://github.com/snakers4/silero-vad/blob/446da2ad95fc90d67a3b12e12ea3f5410b9b3ec4/LICENSE)
(MIT, © 2020–present Silero Team). The authors credit ESPnet YODAS v3
and kotib.ai for collaboration on the Uzbek model. The Mac app includes
[the license texts and attribution](macos/App/Resources/TinyASR-Licenses.txt).

## Trademarks

"Google", the Google logo, the Gemini spark, and related marks are trademarks of
Google LLC. This repository ships no Google logo assets; the app icon and menu bar
glyph are original works.
