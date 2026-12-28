<div align="center">

<img src="docs/images/icon.png" width="104" alt="">

# WhisperJot

**Hold <kbd>fn</kbd> on Mac or <kbd>Right Ctrl</kbd> on Windows, speak, and release to type at your cursor.**

Open-source dictation for macOS and Windows. Run it on your device or bring your own cloud API key.

[**Download WhisperJot 0.2.1 for Mac**](https://github.com/cyanxxy/whisperjot/releases/download/0.2.1/WhisperJot-0.2.1.dmg) · [Direct installer](https://github.com/cyanxxy/whisperjot/releases/download/0.2.1/WhisperJot-0.2.1.pkg) · [Release notes](https://github.com/cyanxxy/whisperjot/releases/tag/0.2.1)

Apple silicon · macOS 26 or later · Signed and notarized

[**Windows installers**](https://github.com/cyanxxy/whisperjot/releases/tag/0.2.0) · [Windows setup](windows/README.md)

Windows 10 version 1809 or later · x64 and Arm64

<img src="docs/images/pill-listening.png" width="480" alt="WhisperJot recording hands-free, with a timer, audio level, and Stop button">

[Get started](#get-started) · [Update on Mac](#update-on-mac) · [Mac permissions](#check-mac-permissions) · [Transcription options](#transcription-options) · [Privacy](#privacy) · [Functional programming and formal verification](#functional-programming-and-formal-verification)

</div>

Dictate a reply in Mail, take notes, or describe a bug in your editor. With
**Smart transcription** on a supported service, you can correct yourself as you speak.

> **You say** “Let's meet on Thursday, um, actually Friday at two.”
>
> **You get** “Let's meet on Friday at 2.”

WhisperJot requires no account or subscription and collects no telemetry.
Cloud providers may charge for usage.

## Get started

**Windows** — Choose the x64 installer for an Intel or AMD PC, or Arm64 for a Snapdragon PC. Open **Settings → Transcription** and choose a service. Click in a text field and hold **Right Ctrl** while you speak.

**Mac**

Open the [disk image](https://github.com/cyanxxy/whisperjot/releases/download/0.2.1/WhisperJot-0.2.1.dmg)
and double-click **Install WhisperJot.pkg**, or open the
[standalone installer](https://github.com/cyanxxy/whisperjot/releases/download/0.2.1/WhisperJot-0.2.1.pkg)
directly. Both install WhisperJot in **Applications**. macOS may ask for an
administrator password. Already installed? See [Update on Mac](#update-on-mac).

If you prefer [Homebrew](https://brew.sh), use the project’s tap for both
installation and updates.

```bash
brew tap cyanxxy/whisperjot https://github.com/cyanxxy/whisperjot.git
brew install --cask cyanxxy/whisperjot/whisperjot
```

1. Open **WhisperJot** from **Applications**. Its waveform icon appears in the menu bar. Choose **Apple Speech** to try dictation without an API key, or select another transcription service.
2. Select your microphone and grant the permissions to record audio and type in other apps.
3. Click in **Try it**, hold <kbd>fn</kbd>, and say a sentence. Release the key to see your words appear.

| To… | Use |
| --- | --- |
| Dictate | Hold <kbd>fn</kbd> while you speak, then release it. |
| Go hands-free | Tap <kbd>Space</kbd> while holding <kbd>fn</kbd>, then let go. |
| Finish hands-free dictation | Tap <kbd>fn</kbd> again or click **Stop**. |
| Cancel before insertion | Press <kbd>Esc</kbd>. |

If <kbd>fn</kbd> opens the emoji picker, choose **Right Command**, **Right Option**,
or **Right Control** in **Settings → General**. You can also enable double-tap
for hands-free recording.

### Update on Mac

Finish your dictation and quit WhisperJot from the menu bar. Use the update
method that matches how you installed it, then reopen the app from **Applications**.

- **DMG, package or earlier ZIP** — Run the [latest Mac installer](https://github.com/cyanxxy/whisperjot/releases/download/0.2.1/WhisperJot-0.2.1.pkg).
  It replaces the app in **Applications** and leaves settings, Dictionary and
  History in place. If Finder reports that an item already exists, use the
  package directly and skip dragging the app.
- **Homebrew** — Run `brew update` followed by
  `brew upgrade --cask cyanxxy/whisperjot/whisperjot`.
- **Source build** — Follow the [build instructions](#build-and-test).
  Switching to a signed release may require [granting permissions again](#check-mac-permissions).

### Check Mac permissions

In **System Settings → Privacy & Security → Microphone**, enable WhisperJot
to record dictation. For the shortcut and typing, return to **Privacy & Security**
and find the list for your Mac.

| macOS | Typing permission |
| --- | --- |
| 26 | Accessibility |
| 27.0–27.2 | Device Control and Data Access |
| 27.3 or later | System & App Protection Override. You can choose specific apps. |

If WhisperJot is missing from the typing list, click **+** and select it from Applications.
If a permission looks enabled but stops working after changing builds, open
the WhisperJot menu. Choose **Reset Typing Permission** or **Reset Microphone
Permission** for the affected permission, then approve access again.
Each reset applies only to WhisperJot. A managed restriction requires help
from your administrator.

## Transcription options

Choose a service and the languages you speak in **Settings → Transcription**.

| Service | Where it runs | What you need |
| --- | --- | --- |
| Apple Speech | On your Mac | macOS downloads any missing language files. |
| NVIDIA Parakeet | On your Mac, with live transcription | Download v3 or Ultra once. Allow a few minutes for the first setup. |
| Whisper, Qwen3-ASR, SenseVoice, GigaAM | On your Mac | Choose a GGUF model. The Mac download includes the runtime. |
| Google Gemini (default), Microsoft MAI, xAI Grok | Cloud, with live and smart transcription | Your provider's API key. Microsoft also requires your Azure resource name. |
| ElevenLabs Scribe | Cloud, with smart transcription after you finish | Your ElevenLabs API key. |
| OpenAI, Meta Muse, OpenRouter | Cloud | Your provider's API key. OpenRouter gives you a choice of models. |

## Correct and recover dictations

Use the **Dictionary** to keep names and technical terms like `gRPC` spelled
the way you write them. WhisperJot can learn from edits you make just after
dictating. Review or undo learned words in the Dictionary, or turn off
**Learn words from your edits** in **Settings → Dictation**.

Open **History** to copy a transcript, correct it with **Fix**, or replay
a saved recording. If your Mac sleeps while you dictate, WhisperJot queues
the recording for wake. The result goes to History so it won't appear in
a different window when you return.

**Retry** transcribes the saved audio with the service you currently have
selected. Check that selection before retrying a recording.

## Privacy

- **On-device models** process audio locally. Leave an on-device service
  selected to keep retries local too.
- **Cloud services** receive audio directly from your Mac. Requests can
  include Dictionary terms and language hints. **Use words on screen** is
  off by default. Turning it on can add terms from the active window.
- **History** lives on your Mac. The default audio retention period is seven
  days. Change it in **Settings → Privacy & Storage**. API keys stay in
  macOS Keychain.
- **Secure input** blocks dictation into password fields. If secure input
  turns on mid-dictation, check History for the transcript.

> [!IMPORTANT]
> Automatic retries wait for the original service. If the recording loses
> its metadata, use **Retry** in History. Check your selected service first
> because a manual retry sends the audio to that service. Older recordings
> made before service tracking use the current selection.

The [privacy guide](docs/PRIVACY.md) lists network destinations, model
downloads, and what WhisperJot reads when it learns a correction.

## Functional programming and formal verification

WhisperJot uses **functional programming** to separate decisions from
actions. The Swift [dictation state machine](macos/JotCore/Sources/SessionCoordinator/DictationStateMachine.swift)
is a pure function. Give it the current state and an event, and it returns
the next state or ignores the event. The [coordinator](macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
handles the microphone, file writes, and insertion into other apps.

**What happens if you press Esc just before a transcript arrives?**
The state changes from `transcribing` to `cancelled`. A late `transcriptReady`
event has no transition to `inserting` from that state. The
[model checker](verification/check.py) examines all 1,204 combinations
of 28 reachable states and 43 events, including events the app must ignore.
A [Swift test](macos/JotCore/Tests/JotCoreTests/SharedVectorSessionTests.swift)
checks that the [transition table](shared/vectors/state-machine.json)
matches the implementation.

WhisperJot also uses **formal verification** for properties that span
many possible inputs. For example, when a local model splits a long
recording, [Z3 checks that the modeled ranges cover every audio sample
exactly once](verification/audio/README.md#symbolic-checks). A skipped
or duplicated sample at a cut would violate that rule.

Lean 4 checks **24 theorems** about the [session state machine](verification/session/README.md)
and [recording pill](verification/hud/README.md#lean-proofs). For example,
when a hands-free session is locked, the pill offers Stop and the session
accepts it as a request to finalize the recording.

The cross-platform Z3 suite checks **481 proof obligations** and includes
**146 negative controls** that must produce counterexamples. These proofs
apply to specific models and assumptions. They do not establish end-to-end
correctness or guarantee recognition accuracy. The [verification report](verification/README.md)
documents the checks, fixes, and open findings. The [scope map](verification/SCOPE.md)
shows which behaviors still need evidence.

## Build and test

For a source build, install **Xcode 27 or later** and open it once to finish
setup. Then install [XcodeGen](https://github.com/yonaskolb/XcodeGen) with
[Homebrew](https://brew.sh).

```bash
brew install xcodegen
git clone https://github.com/cyanxxy/whisperjot.git
cd whisperjot
./macos/scripts/install.sh
```

For GGUF models, run [build-transcribe.sh](macos/scripts/build-transcribe.sh)
before the installer. The [installer](macos/scripts/install.sh) builds the app,
copies it to `/Applications`, and opens it. To update a source build, run
`git pull --ff-only` and rerun the installer.

> [!TIP]
> The installer uses your Apple Development certificate when available.
> Without one, you may need to grant permissions and enter API keys again
> after rebuilding. Set up signing in **Xcode → Settings → Accounts**.

| Command | What it runs |
| --- | --- |
| `./scripts/test.sh macos` | Swift tests for the Mac core |
| `./scripts/build.sh macos` | Debug build of the Mac app |
| `./scripts/test.sh windows` | .NET 10 tests and a portable build on macOS or Linux |
| `./scripts/verify.sh` | Model checks, symbolic proofs, and tests that reproduce known failures |

Read the [verification prerequisites](verification/README.md) before running
the full suite. It exits with a nonzero status while known failures remain.
See the [Windows guide](windows/README.md) for installer and build details.

## Help and contributions

If text stops appearing, check **History** first. Then confirm that your
installed copy has permission to type in **System Settings → Privacy & Security**.

[Report a bug](https://github.com/cyanxxy/whisperjot/issues/new) with your OS
version, transcription service, and steps to reproduce it. Leave out API
keys, recordings, and private transcripts.

For code changes, start with the [contributing guide](CONTRIBUTING.md) and
[development notes](AGENTS.md). The [Swift](macos/JotCore/) and
[C#](windows/src/WhisperJot.Core/) implementations share [test cases](shared/vectors/).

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
