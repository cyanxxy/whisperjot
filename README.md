<div align="center">

<img src="docs/images/icon.png" width="140" alt="WhisperJot icon">

# WhisperJot

### Hold a key. Speak. It types.

Dictation for macOS that lives in your menu bar. Hold `fn`, talk, let go:<br>
clean, punctuated text lands at your cursor, in any app.

<br>

![macOS 26+, Apple silicon](https://img.shields.io/badge/macOS-26%2B%20·%20Apple%20silicon-000000?logo=apple&logoColor=white)
![Windows: in development](https://img.shields.io/badge/Windows-in%20development-0078D4?logo=windows&logoColor=white)
![License](https://img.shields.io/badge/license-Apache%202.0-blue)
![No telemetry](https://img.shields.io/badge/telemetry-none-2EA043)

<br>

<img src="docs/images/pill-listening.png" width="560" alt="The WhisperJot pill while listening">

<sub><a href="#why">Why</a> · <a href="#keys">Keys</a> · <a href="#services">Services</a> · <a href="#history">History</a> · <a href="#privacy">Privacy</a> · <a href="#install">Install</a> · <a href="#how-it-works">How it works</a> · <a href="#troubleshooting">Troubleshooting</a></sub>

<sub>Created by <a href="https://github.com/cyanxxy">Mansour Damanpak</a> · based on <a href="https://github.com/google-gemini/jot-gemini-transcribe-macOS">Jot</a> by Ammaar Reshi</sub>

</div>

---

<a id="why"></a>

## ✨ Why WhisperJot

<table>
<tr>
<td width="50%" valign="top">

**🎙️ One key, every app**<br>
Hold `fn` and speak into Mail, Slack, Xcode, Terminal, a browser, anything
with a cursor. Let go and the text is there.

</td>
<td width="50%" valign="top">

**🧠 Text, not a transcript**<br>
With a service that has smart cleanup, it drops the "um"s and applies your
self-corrections, so *"at 1pm, actually make it 2"* becomes *"at 2pm"*.
Teach it the names it gets wrong and they stay fixed, whichever service
you use.

</td>
</tr>
<tr>
<td valign="top">

**🔒 Your words never get lost**<br>
Audio is written to disk before anything touches the network. Offline,
crashed, or out of quota? The recording waits and is retried.

</td>
<td valign="top">

**🖥️ Fully on-device, if you want**<br>
NVIDIA Parakeet runs on your Mac's Neural Engine: no key, no network,
a few seconds of speech in well under a second.

</td>
</tr>
</table>

<a id="keys"></a>

## ⌨️ How to use it

| Do this | And WhisperJot… |
|---|---|
| **Hold** `fn` | records while you hold, types when you let go |
| `fn` + `Space` | goes hands-free, so you can let go and keep talking |
| **Double-tap** `fn` | locks hands-free (turn it on in Settings) |
| Tap `fn` again | finishes a hands-free dictation |
| `Esc` | cancels; nothing is typed |

Prefer another key? Use **right ⌘**, **right ⌥** or **right ⌃** instead
(Settings → General). A hands-free take runs up to 10 minutes, with a
heads-up a minute before the end.

<a id="services"></a>

## 🌐 Pick your transcription service

Bring your own key, or none at all. Switch any time in
**Settings → Transcription**. Tone matching (Slack casual, Mail polished,
from the same spoken sentence) is off until you turn it on: it works with
every service, needs a Gemini key, and costs an extra round trip to Gemini
with the transcript text. With another service transcribing it can run on
Apple Intelligence on your Mac instead: no key and nothing sent, but slower
and less thorough. Services without smart cleanup transcribe word for
word.

| Service | Smart cleanup | Live streaming | Runs |
|---|:---:|:---:|---|
| **Google Gemini 3.5 Transcribe** *(default)* | ✓ | ✓ | Cloud, your key |
| **Microsoft MAI-Transcribe-2** | ✓ | ✓ | Cloud, your key |
| **xAI Grok Voice Transcribe 2.0** | ✓ | ✓ | Cloud, your key |
| **ElevenLabs Scribe v2** | ✓ | ✗ | Cloud, your key |
| **OpenAI GPT-Transcribe** | ✗ | ✗ | Cloud, your key |
| **Meta Muse Voice Transcribe** | ✗ | ✗ | Cloud, your key |
| **OpenRouter** (any model in its speech-to-text catalog: Whisper, Deepgram, AssemblyAI, Voxtral, Qwen3-ASR…) | ✗ | ✗ | Cloud, your OpenRouter key |
| **NVIDIA Parakeet** (v3 · Ultra) | ✗ | ✓ | 🖥️ **On your Mac** |
| **Apple Speech** | ✗ | ✗ | 🖥️ **On your Mac** |
| **Local GGUF models** (Whisper · Qwen3-ASR · SenseVoice · GigaAM) | ✗ | ✗ | 🖥️ **On your Mac** |

> [!TIP]
> Parakeet needs a one-time download (about 480 MB for v3, 630 MB for Ultra).
> The very first load compiles the model for the Neural Engine, which takes a
> minute or two. Let it finish; afterwards it loads from cache almost instantly.
> It is the only on-device service that streams while you hold the key.

The other two on-device services ask nothing of you up front. **Apple Speech**
uses the language models macOS already has, shared with system Dictation, so
there is no WhisperJot download at all — Settings asks macOS for a language you
don't have yet. The **GGUF models** cover languages and trade-offs Parakeet
doesn't, each a single pinned file checked against the publisher's SHA-256 as it
downloads; they need the transcribe.cpp runtime, which is an optional local
build (`macos/scripts/build-transcribe.sh`), and the service is hidden entirely
in a build without it.

<a id="history"></a>

## 📓 History, and getting names right

Every dictation lands in **History**, next to the audio it came from: **Retry**
one the network ate, **Fix** a word that came out wrong, copy it again, delete
it. It keeps a running count of words dictated and your average WPM, because
it's nice to know.

Three things keep names and jargon coming out right:

| Switch | What it does |
|---|---|
| **Dictionary** | Add a name or a term and the service is told about it *as you speak*; afterwards its spelling, and the casing of terms like "gRPC" or "iPhone", is enforced the same way whichever service transcribed — cloud or on this Mac. |
| **Learning from your edits** *(on)* | Fix "mansur" to "Mansour" just after it types, and the correction becomes a Dictionary entry — marked ✨, with an Undo. Settings → Dictation. |
| **Words on screen** *(off)* | Borrows up to 30 names from the window you're dictating into, for when there's nothing learned yet — a terminal full of file names, say. Settings → Dictation. |

Audio keeps for **7 days** by default; 24 hours, 30 days, forever or never are
all in **Settings → Privacy & Storage**, next to a one-click **Delete all
history**.

<a id="privacy"></a>

## 🛡️ Privacy

- **No telemetry, no analytics, no phone-home.** Ever. A downloaded release
  can check for updates, and only if you switch that on.
- Audio goes **only** to the service you picked, with your own key, or
  nowhere at all with Parakeet, Apple Speech or a GGUF model.
- With tone matching on, the transcript text (never the audio) also goes to
  Gemini for the rewrite, unless you run tone matching on this Mac.
- API keys live in the **macOS Keychain**, never in files. Transcripts stay in
  **History** on your Mac until you delete them.
- It refuses to type into password fields.

The full list of network hosts is in [docs/PRIVACY.md](docs/PRIVACY.md).

<a id="install"></a>

## 🚀 Install

You need **macOS 26+** on an **Apple silicon Mac** — any M-series — and
**Xcode 27+**.

Apple silicon only, not a universal build, and that is a real restriction
rather than a tautology: Apple's own compatibility list for macOS 26 still
includes four Intel Macs (the 2019 16-inch MacBook Pro, the 2020 four-port
13-inch MacBook Pro, the 2020 iMac and the 2019 Mac Pro). None of them has a
Neural Engine for Core ML to use, and the on-device models are the point of
this app: Parakeet and Apple's own transcriber run on the Neural Engine, and
the GGUF runtime is Metal. An Intel slice could only ever be a CPU-only
shadow of the app — and once that runtime is built it does not link for
x86_64 at all.

### Let your coding agent do it

Paste this into Claude Code, Codex, Cursor, Copilot CLI, Gemini CLI, or
whatever terminal agent you already have:

```text
Install WhisperJot on my Mac from source: https://github.com/cyanxxy/whisperjot

1. Check I'm on macOS 26+ with Xcode 27+ (`sw_vers`, `xcodebuild -version`).
   Stop and tell me if I'm not, and don't try to work around it.
2. `brew install xcodegen` if it isn't already there.
3. Clone it somewhere sensible, or `git pull` if I already have it. The repo
   is private, so use `gh repo clone cyanxxy/whisperjot` or SSH.
4. Run `./macos/scripts/install.sh` from the clone. It builds a Release copy,
   quits any running WhisperJot, installs it to /Applications and opens it.
   The build takes a few minutes; don't interrupt it.
5. If it says no Apple Development certificate was found, tell me: I should
   sign in with any Apple ID in Xcode → Settings → Accounts and run it again,
   or macOS will forget the typing permission on every single update.
6. Don't edit any files in the repo, and don't commit or push anything.

Then tell me, in your own words, what setup is about to ask for: a
transcription service and its API key (or Parakeet, which needs no key),
the microphone, and permission to type at my cursor. For that last one, on
macOS 27 the list is System Settings → Privacy & Security → "Device Control
and Data Access", and macOS raises no dialog of its own any more, so I may
have to add WhisperJot with the + button. On macOS 26 it's called
"Accessibility" and the usual prompt still appears. Check which I'm on and
tell me only the one that applies.
```

> [!TIP]
> If the agent has no GitHub access, do step 3 yourself and let it take over
> from step 4. Nothing after the clone needs network beyond the build.

### Or do it yourself

```bash
brew install xcodegen
git clone git@github.com:cyanxxy/whisperjot.git
cd whisperjot
./macos/scripts/install.sh
```

`install.sh` builds an optimized copy, quits any WhisperJot that's running
(saving a dictation in progress), installs it in `/Applications` and opens it.
Run it again any time to update.

<details>
<summary><b>About signing, and why it matters for the typing permission</b></summary>

<br>

The script signs with the Apple Development certificate in your keychain and
finds your team on its own, so macOS remembers WhisperJot's permission to type
across updates. Any Apple ID works: sign in once in **Xcode → Settings →
Accounts**. The first signing asks for your login password; choose
**Always Allow**.

No certificate? It still installs, signed ad hoc, but then you'll grant the
permission again after every install, because each rebuild looks like a
different app to macOS.

</details>

A short setup walks you through picking a service, the microphone, and
permission to type at your cursor: the list called **Device Control and Data
Access** in System Settings on macOS 27, and **Accessibility** on macOS 26.
It ends with a place to try it.

<div align="center">
<img src="docs/images/try-it.png" width="520" alt="Setup's Try it screen">
</div>

<a id="how-it-works"></a>

## 🔧 How it works

```mermaid
flowchart LR
    A[Hold fn] --> B[Record to disk]
    B --> C{Service}
    C -->|Cloud| D[Your chosen API]
    C -->|On-device| E[Parakeet · Apple Speech · GGUF]
    D --> F[Dictionary & tone]
    E --> F
    F --> G{Insert}
    G -->|1| H[Accessibility API]
    G -->|2| I[Guarded paste]
    G -->|3| J[Clipboard, only if the OS forbids typing]
    F --> K[(History)]
```

Your words go where your cursor is when they're ready, even if you switched
apps while they were transcribing; you never have to press ⌘V. Insertion tries
the cleanest method first and checks the text didn't already land, so nothing
arrives twice.

## 🪟 Windows

A Windows version is being built in [`windows/`](windows/README.md): the same
app, ported rather than rewritten, in C# on .NET 10 with a WinUI 3 interface.
Hold **Right Ctrl** (Windows has no `fn` key), speak, let go.

**Every Windows it can run on, on both architectures**, unlike the Mac side:
**Windows 10 version 1809 (build 17763) or newer, including Windows 11**, on
**x64 and Arm64**. 1809 is the oldest client the Windows App SDK supports, so
it is the floor here too, and the Arm build is compiled for Arm rather than
left to x64 emulation. There's no 32-bit x86 build.

**Not ready to install yet.** The logic, the Windows layer and the tray app all
exist and the logic is tested, but the app is not being built at the moment
(its CI is switched off to save cost), none of it has been tried by hand on a
real PC, and there's no signed installer. Developers can follow along in
[windows/README.md](windows/README.md).

<a id="troubleshooting"></a>

## 🩺 Troubleshooting

<details>
<summary><b>It stopped typing, and only offers the clipboard chip</b></summary>

<br>

WhisperJot has lost its permission to type: **System Settings → Privacy &
Security → Device Control and Data Access** on macOS 27, or **Accessibility**
on macOS 26. Ad-hoc builds (no certificate, or `./macos/scripts/build.sh` on
its own) look like a new app to macOS after every rebuild, even though the
switch in that list still looks on. Install with `./macos/scripts/install.sh`
and a signing certificate so the permission survives updates, keep a single
copy of the app, then reset and grant it again:

```bash
tccutil reset Accessibility io.github.cyanxxy.whisperjot
```

</details>

<details>
<summary><b>The Mac got busy right after choosing Parakeet</b></summary>

<br>

That's the one-time Neural Engine compile. Leave WhisperJot running until it
says Parakeet is ready; quitting midway throws the work away.

</details>

<details>
<summary><b>The <code>fn</code> key opens the emoji picker</b></summary>

<br>

Set **System Settings → Keyboard → Press 🌐 key to** *Do Nothing*, or pick
another dictation key in WhisperJot's Settings.

</details>

## 🧑‍💻 Development

```bash
./scripts/test.sh            # every suite this machine can run
./scripts/build.sh macos     # xcodegen + Debug build of the Mac app
./scripts/build.sh windows   # build the Windows projects
swift test --package-path macos/JotCore --filter InsertionCoordinatorTests   # one class
```

| Folder | What's in it |
|---|---|
| `macos/JotCore/` | All the Mac logic, as a headless Swift package, tested without launching the app |
| `macos/App/` | The AppKit/SwiftUI shell: menu bar, pill, windows |
| `windows/` | The Windows app in progress (.NET 10, WinUI 3); see [windows/README.md](windows/README.md) |
| `shared/` | What both apps read: test vectors that keep the two in step, the cleanup eval corpus, and the app's identity |
| `docs/` | Privacy, releasing, and design notes |

The Xcode project is generated from `macos/project.yml` (`cd macos && xcodegen
generate`); it is not checked in, so never edit or commit the `.xcodeproj`.

Rules both apps implement — the session state machine, the hotkey grammar, the
validation gate, error mapping, request shapes, the Dictionary, and edit
learning — are pinned by JSON in `shared/vectors/`: the Swift suite generates
and checks it, the C# suite replays it, so the two can't quietly drift apart.
Change the Swift first, then regenerate:

```bash
JOT_WRITE_VECTORS=1 swift test --package-path macos/JotCore --filter SharedVector
```

Contributors and coding agents: start with [AGENTS.md](AGENTS.md), then
[CONTRIBUTING.md](CONTRIBUTING.md).

## 🙏 Credits

WhisperJot is built on [**Jot**](https://github.com/google-gemini/jot-gemini-transcribe-macOS)
by [Ammaar Reshi](https://x.com/ammaar) (© 2026 Google LLC). The hotkey grammar
was shaped by studying [**Hex**](https://github.com/kitlangton/Hex) by
[Kit Langton](https://github.com/kitlangton) (MIT, now at
[anomalyco/hex](https://github.com/anomalyco/hex)) — the 0.3-second line between a
tap and a hold is its idea, learned from how it behaves rather than from its
code. Checking that a paste was taken, pressing Return after it and keeping
other programs' Vulkan layers out of the Windows app follow
[**Handy**](https://github.com/cjpais/Handy) by CJ Pais (MIT): its ideas and
two of its timings, none of its code. On-device transcription uses
[NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)
(CC-BY-4.0) through [FluidAudio](https://github.com/FluidInference/FluidAudio).
Neither app is an official Google product.

Licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<div align="center">
<br>
<sub>Made with 🎙️ on a Mac</sub>
</div>
