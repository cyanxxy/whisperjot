<div align="center">

<img src="docs/images/icon.png" width="104" alt="">

# WhisperJot

**Hold <kbd>fn</kbd>, speak, and release to type at your cursor.**

Open-source dictation for the Mac menu bar. Transcribe offline on Apple silicon<br>
or use a cloud service with your own API key.

<img src="docs/images/pill-listening.png" width="480" alt="WhisperJot recording speech, with a timer, audio level, and stop button">

[Install on macOS](#install-on-macos) · [Choose a service](#choose-a-service) · [Privacy](#privacy) · [Windows progress](windows/README.md)

</div>

Write an email, reply in chat, or dictate a bug report without switching apps.
With **Smart transcription** enabled on a supported service, you can even
change your mind mid-sentence.

> **You say** “Let's meet on Thursday, um, actually Friday at two.”
>
> **You get** “Let's meet on Friday at 2.”

WhisperJot requires no account or subscription and collects no telemetry.
Cloud providers may charge for API usage.

## Install on macOS

You'll need an **Apple silicon Mac** running **macOS 26 or later**.

1. [Download WhisperJot for Mac](https://github.com/cyanxxy/whisperjot/releases/download/0.1.0/WhisperJot-0.1.0-macOS-arm64.zip).
2. Unzip the download and drag **WhisperJot.app** to **Applications**.
3. Open WhisperJot and follow the setup prompts.

The [Windows app](windows/README.md) is still in development.

### Build from source

For a local build, install **Xcode 27 or later** and
[XcodeGen](https://github.com/yonaskolb/XcodeGen).

Open Xcode once to finish setup. In Terminal, install XcodeGen with
[Homebrew](https://brew.sh) if needed, then clone and install WhisperJot.

```bash
brew install xcodegen
git clone https://github.com/cyanxxy/whisperjot.git
cd whisperjot
./macos/scripts/install.sh
```

The [installer](macos/scripts/install.sh) checks your setup, builds WhisperJot,
installs it in `/Applications`, and opens it. To update, run `git pull --ff-only`
in the same folder and run the installer again.

> [!TIP]
> The installer uses your Apple Development certificate if you have one.
> Without one, you may need to grant permissions and enter API keys again
> after rebuilding. You can set up signing in **Xcode → Settings → Accounts**.

## Your first dictation

1. Choose a service in setup. For an offline start, pick **Apple Speech** or
   download **Parakeet**. Neither needs an API key.
2. Select your microphone and follow the prompts to let WhisperJot hear you
   and type in other apps.
3. Click in the **Try it** field, hold <kbd>fn</kbd> while you speak, then
   release it. Try the same thing in Notes, Mail, or your editor.

| Action | Shortcut |
| --- | --- |
| Dictate | Hold <kbd>fn</kbd> and release to finish |
| Keep talking hands-free | Tap <kbd>Space</kbd> while holding <kbd>fn</kbd>, then let go |
| Finish hands-free dictation | Tap <kbd>fn</kbd> again |
| Cancel without typing | Press <kbd>Esc</kbd> |

If <kbd>fn</kbd> opens the emoji picker, choose **Right Command**, **Right
Option**, or **Right Control** in **Settings → General**. You can also enable
double-tap to start hands-free dictation.

## Choose a service

Switch services and set the languages you speak in **Settings → Transcription**.
The Dictionary and History work across services.

| If you want… | Choose | How it works |
| --- | --- | --- |
| On-device dictation with macOS language support | **Apple Speech** | Uses system speech models. macOS can fetch missing languages. |
| Live transcription offline | **NVIDIA Parakeet** | Download v3 or Ultra once. The first launch takes a few minutes while your Mac prepares the model. |
| More local models | **Whisper**, **Qwen3-ASR**, **SenseVoice**, or **GigaAM** | The Mac download includes the GGUF runtime. For a source build, run [build-transcribe.sh](macos/scripts/build-transcribe.sh) before installing. |
| Smart transcription and live streaming | **Google Gemini** (default), **Microsoft MAI**, or **xAI Grok** | Use your own API key. Microsoft also requires your Azure resource name. |
| Smart transcription after you finish | **ElevenLabs Scribe** | Use your ElevenLabs key. |
| Other cloud models | **OpenAI**, **Meta Muse**, or **OpenRouter** | Use a provider key, or choose among models with one OpenRouter key. |

## Names, corrections, and missed dictations

**The Dictionary** keeps names and technical terms like `gRPC` spelled the way
you write them. WhisperJot can learn from corrections you make just after
dictating. Review or undo learned words in the Dictionary, or turn off
**Learn words from your edits** in **Settings → Dictation**.

**History** lets you replay a recording, copy the text, or use **Fix** to
correct it. WhisperJot saves audio locally as you speak, so if your connection
drops you can recover the recording without saying it all again.

Automatic retries normally use the original service. If a recording loses
its metadata, [recovery can use your current selection](verification/reconciliation/README.md#automatic-retry-after-metadata-loss).
Clicking **Retry** also uses your current selection. Check it before retrying
a recording.

## Privacy

- **On-device transcription** processes audio on your Mac. To keep retries
  local too, leave an on-device service selected.
- **Cloud transcription** sends audio directly to the service you select.
  Requests can include Dictionary terms and language hints. **Use words on
  screen** is off by default. If enabled, it can also include names and terms
  from the active window.
- **Storage** is local. API keys go in macOS Keychain. By default, WhisperJot
  keeps audio for seven days. Change retention or delete your history in
  **Settings → Privacy & Storage**.
- **Secure input** blocks dictation into password fields. If a password field
  becomes active mid-dictation, look in History for the transcript.

Read the [privacy guide](docs/PRIVACY.md) for network destinations, model
downloads, and details of what WhisperJot reads when it learns a correction.

## Help and development

If text stops appearing at your cursor, check **History** first. Then reopen
the typing permission from WhisperJot and make sure the installed copy is
enabled in **System Settings → Privacy & Security**. The permission's name
varies by macOS version.

[Report a bug](https://github.com/cyanxxy/whisperjot/issues/new) with your
OS version, transcription service, and steps to reproduce it. Please leave
out API keys, recordings, and private transcripts.

For code changes, start with the [contributing guide](CONTRIBUTING.md) and
[development notes](AGENTS.md). The [Swift](macos/JotCore/) and
[C#](windows/src/WhisperJot.Core/) implementations share [test cases](shared/vectors/).

```bash
./scripts/test.sh macos       # Swift tests
./scripts/build.sh macos      # Debug build
./scripts/test.sh windows     # .NET 10 tests and portable build on macOS or Linux
```

## Credits and license

[**Mansour Damanpak**](https://github.com/cyanxxy) created WhisperJot as a fork
of [**Jot**](https://github.com/google-gemini/jot-gemini-transcribe-macOS)
by [Ammaar Reshi](https://x.com/ammaar) (© 2026 Google LLC). WhisperJot is an
independent project and is unaffiliated with Google.

- [NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)
  (CC BY 4.0) runs on Mac through [FluidAudio](https://github.com/FluidInference/FluidAudio).
- [Hex](https://github.com/anomalyco/hex) by Kit Langton inspired the hotkey
  behavior, audio splitting, and handling of Windows shell surfaces.
- [Handy](https://github.com/cjpais/Handy) by CJ Pais inspired paste verification,
  optional Return after pasting, and Vulkan layer handling on Windows.

WhisperJot is licensed under the [Apache License 2.0](LICENSE).
See [third-party notices](THIRD_PARTY_NOTICES.md) for dependency and model licenses.
