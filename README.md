<div align="center">

<img src="docs/images/whisperjot-voice.png" alt="" width="96">

# WhisperJot

**Hold a key, speak, and release to type at your cursor.**

Open-source dictation for Mac and Windows. Run it on your device or use your own cloud API key.

[**Download for Mac · 0.3.0**][dmg] &nbsp; · &nbsp; [**Windows installers · 0.2.0**][windows] &nbsp; · &nbsp; [Release notes][release]

<img src="docs/images/dictation.svg" width="100%" alt="Smart transcription example. You say “Let’s meet on Thursday… um, actually Friday at two.” WhisperJot types “Let’s meet on Friday at 2.”">

<sub>Smart transcription can remove filler words and follow spoken corrections on supported services.</sub>

</div>

## Get started

### Mac

**Apple silicon · macOS 26 or later · Signed and notarized**

1. Open the [DMG][dmg], run **Install WhisperJot.pkg**, then open **WhisperJot** from Applications.
2. Choose **Apple Speech** to start without an API key. Follow the prompts for microphone and typing access.
3. In **Try it**, hold <kbd>fn</kbd>, say a sentence, and let go. Then try it in Mail, Notes, or your editor.

**Upgrading?** Run the same installer and quit WhisperJot when prompted. It replaces the app in Applications and keeps your settings, Dictionary, and History. To revisit setup, choose **Run Setup…** from the waveform menu.

<details>
<summary>Preview the practice screen</summary>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/try-it-dark.png">
    <img src="docs/images/try-it.png" width="680" alt="The Try it screen shows which key to hold, a sample sentence, and an editable practice field.">
  </picture>
</p>

</details>

<details>
<summary>Install with Homebrew or download the ZIP</summary>

Review the [Homebrew cask](Casks/whisperjot.rb) first. The trust command applies only to WhisperJot. Skip that line if your version of Homebrew predates `brew trust`.

```sh
brew tap cyanxxy/whisperjot https://github.com/cyanxxy/whisperjot.git
brew trust --cask cyanxxy/whisperjot/whisperjot
brew install --cask cyanxxy/whisperjot/whisperjot
```

For Homebrew upgrades, run `brew update` and `brew upgrade --cask cyanxxy/whisperjot/whisperjot`.

You can also [download the app as a ZIP][zip] or [get the installer package][pkg]. [SHA-256 checksums][checksums] cover all three Mac downloads.

</details>

### Windows

**Windows 10 version 1809 or later** · [Intel or AMD (x64)][x64] · [Windows on Arm (Arm64)][arm64]

Run the installer, choose a service in **Settings → Transcription**, then hold <kbd>Right Ctrl</kbd> in a text field while you speak. [Windows setup and feature support](windows/README.md)

## Using WhisperJot on Mac

| Action | Shortcut or menu |
| --- | --- |
| Dictate hands-free | Hold <kbd>fn</kbd>, tap <kbd>Space</kbd>, then release. Tap <kbd>fn</kbd> again or click **Stop** to finish. |
| Cancel before insertion | Press <kbd>Esc</kbd>. |
| Paste your last dictation | Choose **Paste Last Transcript** from the waveform menu or assign a shortcut in **Settings → General**. |
| Correct a name | Use **Fix** in History or add the spelling to your **Dictionary**. |
| Recover a recording | Open **History** to replay saved audio, copy text, or retry transcription. |

<details>
<summary>Fix microphone, typing, or Globe key conflicts</summary>

Open **Settings → General** to test the microphone or check typing access. The level test stays on your Mac and saves no audio. **Try it** runs a real dictation with your selected service.

If macOS asks you to enable typing, open **System Settings → Privacy & Security**. Look for **Accessibility** on macOS 26, **Device Control and Data Access** on 27.0–27.2, or **System & App Protection Override** on 27.3 or later. You can limit access to selected apps on 27.3 or later.

If <kbd>fn</kbd> opens the emoji picker, choose another dictation key in **General** or set **Press 🌐 key to → Do Nothing** in macOS Keyboard settings. This step is optional.

</details>

## Where your words go

Choose a service in **Settings → Transcription**. WhisperJot needs no account and collects no telemetry. On-device models keep audio on your Mac. Cloud providers receive the audio and may charge for usage.

| Mac transcription options | Runs on | Smart | Live |
| --- | --- | :---: | :---: |
| Apple Speech | Mac | — | — |
| NVIDIA Parakeet | Mac | — | ✓ |
| Telegram TinyASR (builds with the decoder) | Mac | — | — |
| Local GGUF models, including Whisper and Qwen3-ASR | Mac | — | — |
| Gemini, Microsoft MAI, xAI Grok | Cloud | ✓ | ✓ |
| ElevenLabs Scribe | Cloud | ✓ | — |
| OpenAI, Meta Muse, OpenRouter | Cloud | — | — |

**TinyASR** transcribes after you release the key. Choose one language and pack,
then click Download. A pack takes 30–40 MB to download, plus about 2 MB
for the shared speech detector on first use. Your audio stays on the Mac.
No Telegram account is needed. [Available languages and scripts](docs/design/transcription/packs.md)

Mac API keys live in Keychain. History stays on your Mac, with seven days of audio retention by default. Change it in **Settings → Privacy & Storage**.

**Before retrying**, check the selected service. Manual retries use that service, even for audio originally recorded with a local model. Automatic retries wait for the original service when known. New recordings also remember the OpenRouter model, TinyASR pack and language, or a digest of the Gemini endpoint or Microsoft Azure resource.

If Live returns words but the on-device detector hears silence, the Mac app keeps the audio in History for manual Retry. It discards the disputed text and never resends that recording automatically. [Read the privacy guide](docs/PRIVACY.md)

## Build and test

For the Mac app, use Xcode 27 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen). From the repository root, run `./scripts/build.sh macos` for a Debug build or `./macos/scripts/install.sh` to install a Release build. [Windows build instructions](windows/README.md)

For TinyASR in a source build, install Rust 1.96.0 and run
`./macos/scripts/build-tinyasr.sh` before the Mac build or install command.
The library builds separately from GGUF. A build without it still runs
and keeps an existing TinyASR selection local.

- `./scripts/test.sh` runs the standard suites available on your machine.
- `./scripts/verify-dictation.sh` checks the Mac dictation flow against Lean proofs and replays failure cases.
- [Verification results](verification/README.md) cover the [state machine](macos/JotCore/Sources/SessionCoordinator/DictationStateMachine.swift), shared [Swift and C# test cases](shared/vectors/), and known failures in the extended checks.

[Contribute](CONTRIBUTING.md) · [Report a bug](https://github.com/cyanxxy/whisperjot/issues/new) · [Apache 2.0 license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)

## Credits

[**Mansour Damanpak**](https://github.com/cyanxxy) created WhisperJot as an independent fork of [**Jot**](https://github.com/google-gemini/jot-gemini-transcribe-macOS) by [Ammaar Reshi](https://x.com/ammaar) (© 2026 Google LLC). WhisperJot is unaffiliated with Google.

[NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) (CC BY 4.0) runs on Mac through [FluidAudio](https://github.com/FluidInference/FluidAudio). [Hex](https://github.com/anomalyco/hex) by Kit Langton inspired the shortcut and audio handling. [Handy](https://github.com/cjpais/Handy) by CJ Pais inspired paste verification, optional Return after pasting, and Windows Vulkan handling.

[dmg]: https://github.com/cyanxxy/whisperjot/releases/download/0.3.0/WhisperJot-0.3.0.dmg
[pkg]: https://github.com/cyanxxy/whisperjot/releases/download/0.3.0/WhisperJot-0.3.0.pkg
[zip]: https://github.com/cyanxxy/whisperjot/releases/download/0.3.0/WhisperJot-0.3.0-macOS-arm64.zip
[checksums]: https://github.com/cyanxxy/whisperjot/releases/download/0.3.0/SHA256SUMS.txt
[release]: https://github.com/cyanxxy/whisperjot/releases/tag/0.3.0
[windows]: https://github.com/cyanxxy/whisperjot/releases/tag/0.2.0
[x64]: https://github.com/cyanxxy/whisperjot/releases/download/0.2.0/WhisperJot-0.2.0-x64-setup.exe
[arm64]: https://github.com/cyanxxy/whisperjot/releases/download/0.2.0/WhisperJot-0.2.0-arm64-setup.exe
