<div align="center">

<img src="docs/images/icon.png" width="128" alt="WhisperJot icon">

# WhisperJot

**Hold a key. Speak. It types.**

Dictation for macOS that puts clean, punctuated text wherever your cursor is,
transcribed by the service you choose or entirely on your Mac.

<sub>Created by [Mansour Damanpak](https://github.com/cyanxxy) · macOS 27+ · Apache 2.0</sub>

</div>

---

## Why WhisperJot

Hold `fn`, say what you mean, let go. Your words appear in the app you were
already using: Mail, Slack, your editor, a browser field. There's no window to
switch to, no transcript to copy and no account to create.

- **Choose your engine.** Seven transcription services: Gemini, Microsoft
  MAI-Transcribe-2, ElevenLabs, OpenAI, xAI Grok, Meta Muse, or NVIDIA Parakeet
  running on your Mac with no network at all.
- **It follows a change of mind.** Say *"let's meet at 1pm — actually, no, make
  it 2pm"* and you get **"Let's meet at 2pm."**
- **It never loses your words.** Audio is written to disk from the first
  millisecond. Recordings survive a crash, a force-quit or a flat battery, and
  are recovered on the next launch. Offline dictations wait in a queue, and
  anything that fails can be retried from History.
- **Your vocabulary, spelled right.** Names and jargon in your Dictionary are
  sent to the service as hints. Fix a word WhisperJot got wrong and it learns
  it, on this Mac, with an Undo.
- **Private by design.** Your audio goes from your Mac to the service you picked,
  with your own key, or stays on your Mac with Parakeet. There's no middleman
  server, no account and no analytics.

<div align="center">
<img src="docs/images/pill-listening.png" width="560" alt="The dictation pill while listening">
</div>

## Three gestures

| Gesture | What happens |
|---|---|
| **Hold `fn`** | Records while held. Let go and the text lands at your cursor. |
| **`fn` + tap `Space`** | Hands-free: keeps recording after you let go. Tap `fn` to finish. |
| **`Esc`** | Cancels. Anything longer than 10 seconds is still kept in History. |

`fn` can be swapped for right ⌘, right ⌥ or right ⌃ in Settings → General.
Double-tap to lock hands-free is there too.

## Transcription services

Pick one in **Settings → Transcription**. Each cloud service uses your own API
key, stored in the macOS Keychain and sent only to that company.

| Service | Model | Smart cleanup | Live streaming | Runs |
|---|---|:---:|:---:|---|
| **Google Gemini** (default) | Gemini 3.5 Transcribe | ✓ | ✓ | Cloud |
| **Microsoft** | MAI-Transcribe-2 (+ Streaming) | ✓ | ✓ | Your Azure resource |
| **xAI** | Grok Voice Transcribe 2.0 | ✓ | ✓ | Cloud |
| **ElevenLabs** | Scribe v2 | ✓ | — | Cloud |
| **OpenAI** | GPT-Transcribe | — | — | Cloud |
| **Meta** | Muse Voice Transcribe | — | — | Cloud |
| **NVIDIA Parakeet** | TDT 0.6B v3 · Ultra · Phonon-2 | — | — | **This Mac** |

- **Smart cleanup:** the service removes filler words and applies
  self-corrections while it transcribes. Without it you get exactly what you
  said.
- **Live streaming:** your voice is sent while you speak instead of uploaded
  when you stop, so text arrives sooner. If the stream stumbles, WhisperJot
  falls back to a normal upload, so nothing is lost.
- **Dictionary:** your terms go to every cloud service as hints. With Parakeet
  they correct spellings after transcription instead.
- **Tone matching** (optional, Settings → Dictation): a second Gemini pass makes
  email read like email and chat like chat. It works with any service if you
  also keep a Gemini key.

<div align="center">
<img src="docs/images/settings-transcription.png" width="720" alt="Settings → Transcription with the service cards">
</div>

### On your Mac: Parakeet

Parakeet runs on the Mac's Neural Engine through
[FluidAudio](https://github.com/FluidInference/FluidAudio)'s Core ML builds.
After a one-time download from Hugging Face, no audio ever leaves your Mac and
no key is needed. Pick a model:

| Model | Languages | Best for | Download |
|---|---|---|---|
| Parakeet v3 | 25 European | the original NVIDIA model | ~480 MB |
| **Parakeet Ultra** | 25 European | accuracy: about 20% fewer errors than v3, same speed | ~630 MB |
| Phonon-2 | English | speed and size | ~360 MB |

The chosen model is loaded and warmed up when WhisperJot starts, so even the
first dictation is fast. Typical speed is 100–160× real time, so ten seconds of
speech takes well under a tenth of a second. This Core ML path was chosen over
MLX, which runs on the GPU and measured about 2.6× slower on short clips.

## Install

WhisperJot needs **macOS 27** or later on Apple Silicon.

**From a release:** once a release is published on the
[Releases](../../releases/latest) page, download `WhisperJot-x.y.z.dmg`, drag
WhisperJot to **Applications** and open it from there. Permissions granted to
an app running from a disk image don't stick.

**From source:**

```bash
brew install xcodegen
git clone https://github.com/cyanxxy/jot-gemini-transcribe-Mac-Windows.git
cd jot-gemini-transcribe-Mac-Windows
git checkout jot2
./scripts/build.sh
ditto ~/Library/Developer/Xcode/DerivedData/Jot-*/Build/Products/Debug/WhisperJot.app /Applications/WhisperJot.app
open /Applications/WhisperJot.app
```

### First launch

The app walks you through setup in about two minutes:

1. **Choose how to transcribe.** Paste a [Gemini API key](https://aistudio.google.com/apikey),
   or later pick another service, or download Parakeet in Settings → Transcription.
2. **Allow the microphone.** Say hello and setup moves on by itself.
3. **Allow Accessibility.** macOS requires this for any app that types into
   other apps.
4. **Hold `fn` and talk.**

**Cost:** WhisperJot is free. Cloud services bill your own account at their
rates, and a typical dictation is a few seconds of audio. Parakeet costs
nothing.

## Settings at a glance

| Page | What's there |
|---|---|
| **General** | Dictation key, double-tap lock, start at login |
| **Dictation** | Sounds, Smart transcription, learn from your edits, tone matching, loud-room hearing, Live transcription |
| **Transcription** | The service, its key or model, and the Gemini key |
| **Privacy & Storage** | How long audio is kept, exactly what leaves your Mac, delete all history |
| **Advanced** | Gemini model and endpoint overrides, the legacy endpoint switch |

History and Dictionary sit in the same window, and everything is reachable from
the menu bar icon.

## Privacy

- **Audio** goes only to the service you chose, with your key, or nowhere with
  Parakeet.
- **Transcript text** leaves your Mac only if tone matching is on, and then only
  to Google, once.
- **API keys** live in the macOS Keychain.
- **History and recordings** stay in `~/Library/Application Support/WhisperJot`.
  You choose how long audio is kept: never, 24 hours, 7 days, 30 days or forever.
- **Never:** no telemetry, no analytics, no account, no screenshots, no
  keystroke logging.

Every host WhisperJot talks to is listed in [docs/PRIVACY.md](docs/PRIVACY.md).

## How it works

```
fn down ─▶ record to disk (from t=0) ─▶ fn up ─▶ transcription service ─▶ [tone pass] ─▶ insert at cursor
                                                  (or Parakeet, on-device)      (optional)          │
                                                                                                History
```

- **The microphone is pre-warmed while idle**, so a key press costs 20–40 ms
  instead of 75–150 ms. Pre-warming is not recording: no audio flows and no mic
  indicator appears until you hold the key.
- **Insertion is a ladder.** It tries the Accessibility API first (no
  clipboard), then a guarded paste that restores your clipboard, then a
  "copied — press ⌘V" chip. It never pastes blind into an app that took focus
  mid-dictation.
- **A validation gate** guards the tone pass. If the model *answers* your
  audio instead of transcribing it, WhisperJot keeps the plain transcript.
- **The logic is tested without the app.** `JotCore` is a headless Swift
  package with the state machine, hotkey grammar, audio, every transcription
  service, formatting, insertion and history, covered by 500+ tests.

## Troubleshooting

- **"Paste your key again" after rebuilding from source:** debug builds are
  signed ad-hoc, and macOS treats each rebuild as a new app. WhisperJot asks
  for the key in Settings instead of showing a Keychain password dialog. A
  build signed with your Apple team keeps its keys:
  `./scripts/build.sh DEVELOPMENT_TEAM=<your team id>`.
- **Accessibility looks on but nothing types:** that switch belongs to an
  earlier build. Remove WhisperJot from System Settings → Privacy & Security →
  Accessibility and grant it again; onboarding's Grant button does this for you.
- **`fn` opens the emoji picker:** set System Settings → Keyboard → "Press 🌐
  key to" → **Do Nothing**, or choose another key in Settings → General.
- **Karabiner-Elements is installed:** add WhisperJot to its exclusions if `fn`
  doesn't respond.

## Development

Requires macOS 27+, Xcode 27+ and [xcodegen](https://github.com/yonaskolb/XcodeGen).
The Xcode project is generated from `project.yml` and isn't checked in.

```bash
./scripts/build.sh          # xcodegen + xcodebuild (Debug, ad-hoc signed; no Apple account needed)
./scripts/test.sh           # swift test on JotCore, which is what CI runs
open Jot.xcodeproj          # work in Xcode
```

```
App/            menu bar item, HUD pill, windows, design tokens, icon and sounds
JotCore/        all logic, headless and testable
  HotkeyEngine/         CGEventTap + the hold / lock / cancel grammar
  AudioEngine/          crash-safe capture, device changes, pre-warming
  TranscriptionClient/  Gemini, Live streaming, and Engines/ for every other service
  FormattingPipeline/   tone prompt, validation gate, dictionary rules
  InsertionEngine/      the Accessibility → paste → clipboard ladder
  HistoryStore/         SQLite index, crash recovery, retry queue, retention
scripts/        build, test, DMG, release
docs/           privacy, releasing, design specs
```

While hacking:

```bash
open "whisperjot://settings/transcription"   # also /general /dictation /privacy /advanced /about
open "whisperjot://history"  "whisperjot://dictionary"  "whisperjot://onboarding/5"

# live logs: use /usr/bin/log, because zsh has its own `log` builtin
/usr/bin/log stream --info --predicate 'subsystem == "io.github.cyanxxy.whisperjot"'
```

Transcript text is always logged as `private`.

**Releasing:** `./scripts/release.sh` archives, signs with Developer ID,
notarizes and staples the app, then builds the DMG. It refuses to produce a DMG
that isn't notarized. See [docs/RELEASING.md](docs/RELEASING.md).

**Contributing:** see [CONTRIBUTING.md](CONTRIBUTING.md). The ground rules are
never lose words, no telemetry, and values from the design tokens.

## Credits

WhisperJot is created by [Mansour Damanpak](https://github.com/cyanxxy).

It began as a fork of [Jot](https://github.com/google-gemini/jot-gemini-transcribe-macOS)
by [Ammaar Reshi](https://x.com/ammaar) (© 2026 Google LLC, Apache 2.0). Thank
you for the foundation. Jot is not an officially supported Google product, and
neither is WhisperJot.

Since the fork WhisperJot has added:
- six more transcription services;
- on-device Parakeet with three models;
- live streaming for Microsoft and Grok;
- a redesigned Settings window;
- its own identity.

On-device transcription uses NVIDIA Parakeet TDT 0.6B v3 and its Parakeet
Ultra (Moondream) and Phonon-2 (Fermion Research) derivatives, all CC-BY-4.0,
through FluidInference's [FluidAudio](https://github.com/FluidInference/FluidAudio)
(Apache 2.0).

## License

Apache License 2.0. See [LICENSE](LICENSE). The bundled fonts (Google Sans
Flex, Google Sans Code) are SIL OFL 1.1. Details are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
