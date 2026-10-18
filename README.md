<div align="center">

<img src="docs/images/icon.png" width="128" alt="WhisperJot icon">

# WhisperJot

**Hold a key. Speak. It types.**

<sub>Created by [Mansour Damanpak](https://github.com/cyanxxy) · macOS 27+ · Apache 2.0</sub>

</div>

Hold `fn`, talk, let go: clean, punctuated text lands at your cursor in any app.
Use your own key with a cloud service, or run Parakeet entirely on your Mac.
Every recording is saved to disk first, so your words are never lost.

| Gesture | |
|---|---|
| Hold `fn` | Record; let go to insert |
| `fn` + `Space` | Hands-free; tap `fn` to finish |
| `Esc` | Cancel |

## Transcription services

Choose one in **Settings → Transcription**.

| Service | Smart cleanup | Live streaming |
|---|:---:|:---:|
| Google Gemini 3.5 Transcribe (default) | ✓ | ✓ |
| Microsoft MAI-Transcribe-2 | ✓ | ✓ |
| xAI Grok Voice Transcribe 2.0 | ✓ | ✓ |
| ElevenLabs Scribe v2 | ✓ | — |
| OpenAI GPT-Transcribe | — | — |
| Meta Muse Voice Transcribe | — | — |
| NVIDIA Parakeet, on this Mac (v3 · Ultra · Phonon-2) | — | — |

Parakeet runs on the Neural Engine at 100–160× real time, with no key and no
network after a one-time download. API keys stay in the macOS Keychain. See
[docs/PRIVACY.md](docs/PRIVACY.md).

## Install

```bash
brew install xcodegen
git clone https://github.com/cyanxxy/jot-gemini-transcribe-Mac-Windows.git
cd jot-gemini-transcribe-Mac-Windows && git checkout jot2
./scripts/build.sh
ditto ~/Library/Developer/Xcode/DerivedData/Jot-*/Build/Products/Debug/WhisperJot.app /Applications/WhisperJot.app
open /Applications/WhisperJot.app
```

On first launch, setup asks for a key (or you can download Parakeet later), the
microphone and Accessibility.

## Development

```bash
./scripts/build.sh    # build (ad-hoc signed, no Apple account needed)
./scripts/test.sh     # run the JotCore tests
```

The app's logic lives in `JotCore/`, a headless Swift package; `App/` is the UI.

## Credits

Based on [Jot](https://github.com/google-gemini/jot-gemini-transcribe-macOS) by
[Ammaar Reshi](https://x.com/ammaar) (© 2026 Google LLC). On-device
transcription uses NVIDIA Parakeet (CC-BY-4.0) through
[FluidAudio](https://github.com/FluidInference/FluidAudio). Neither app is an
official Google product.

Apache License 2.0. See [LICENSE](LICENSE) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
