<div align="center">

<img src="docs/images/icon.png" width="140" alt="WhisperJot icon">

# WhisperJot

### Hold a key. Speak. It types.

Dictation for macOS that lives in your menu bar. Hold `fn`, talk, let go:<br>
clean, punctuated text lands at your cursor, in any app.<br>
<sub>A Windows version is in development (<a href="#-windows">status</a>).</sub>

<br>

![macOS 27+](https://img.shields.io/badge/macOS-27%2B-000000?logo=apple&logoColor=white)
![Windows: in development](https://img.shields.io/badge/Windows-in%20development-0078D4?logo=windows&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-5.10-F05138?logo=swift&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-Neural%20Engine-1F6FEB)
![License](https://img.shields.io/badge/license-Apache%202.0-blue)
![No telemetry](https://img.shields.io/badge/telemetry-none-2EA043)

<br>

<img src="docs/images/pill-listening.png" width="560" alt="The WhisperJot pill while listening">

<sub>Created by <a href="https://github.com/cyanxxy">Mansour Damanpak</a> · based on <a href="https://github.com/google-gemini/jot-gemini-transcribe-macOS">Jot</a> by Ammaar Reshi</sub>

</div>

---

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
Smart transcription drops the "um"s and applies your self-corrections:
*"at 1pm — actually, make it 2"* comes out as *"at 2pm"*.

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
<tr>
<td valign="top">

**📖 Learns your words**<br>
Fix a name it got wrong and it's added to your Dictionary, on this Mac,
never sent anywhere.

</td>
<td valign="top">

**🎨 Matches the app you're in**<br>
Optional tone matching makes Slack casual and Mail polished, from the
same spoken sentence. It works with every service and needs a Gemini key.

</td>
</tr>
</table>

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

<div align="center">
<img src="docs/images/pill-processing.png" width="560" alt="The pill while transcribing">
</div>

## 🌐 Pick your transcription service

Bring your own key, or none at all. Switch any time in
**Settings → Transcription**.

| Service | Smart cleanup | Live streaming | Runs |
|---|:---:|:---:|---|
| **Google Gemini 3.5 Transcribe** *(default)* | ✅ | ✅ | Cloud, your key |
| **Microsoft MAI-Transcribe-2** | ✅ | ✅ | Cloud, your key |
| **xAI Grok Voice Transcribe 2.0** | ✅ | ✅ | Cloud, your key |
| **ElevenLabs Scribe v2** | ✅ | — | Cloud, your key |
| **OpenAI GPT-Transcribe** | — | — | Cloud, your key |
| **Meta Muse Voice Transcribe** | — | — | Cloud, your key |
| **NVIDIA Parakeet** (v3 · Ultra) | — | — | 🖥️ **On your Mac** |

> [!TIP]
> Parakeet needs a one-time download (about 480 MB for v3, 630 MB for Ultra).
> The very first load compiles the model for the Neural Engine, which takes a
> minute or two. Let it finish; afterwards it loads from cache almost instantly.

## 🛡️ Privacy

- **No telemetry, no analytics, no phone-home.** Ever.
- Audio goes **only** to the service you picked, with your own key, or
  nowhere at all with Parakeet.
- API keys live in the **macOS Keychain**, never in files.
- Transcripts stay in **History** on your Mac until you delete them; audio is
  pruned on the schedule you choose.
- It refuses to type into password fields.

The full list of network hosts is in [docs/PRIVACY.md](docs/PRIVACY.md).

## 🔧 How it works

```mermaid
flowchart LR
    A[Hold fn] --> B[Record to disk]
    B --> C{Service}
    C -->|Cloud| D[Your chosen API]
    C -->|On-device| E[Parakeet on the Neural Engine]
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
the cleanest method first and pastes only after checking the text didn't
already land, so nothing arrives twice. The clipboard is used only when the
system forbids typing: macOS without the Accessibility permission, or on
Windows a window running as administrator. Password fields get nothing.

## 🚀 Install

You need **macOS 27+**, **Xcode 27+** and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
git clone git@github.com:cyanxxy/whisperjot.git
cd whisperjot
./macos/scripts/install.sh
```

That's it. `install.sh` builds an optimized copy, quits any WhisperJot
that's running (saving a dictation in progress), installs it in
`/Applications` and opens it. Run it again any time to update.

It signs with the Apple Development certificate in your keychain and finds
your team on its own, so macOS remembers WhisperJot's Accessibility
permission across updates. Any Apple ID works: sign in once in
**Xcode → Settings → Accounts**. The first signing asks for your login
password; choose **Always Allow**. No certificate? It still installs, signed
ad hoc, but then you'll grant Accessibility again after every install.

A short setup walks you through picking a service, the microphone, and
Accessibility, and ends with a place to try it:

<div align="center">
<img src="docs/images/try-it.png" width="520" alt="Setup's Try it screen">
</div>

## 🪟 Windows

A Windows version is being built in [`windows/`](windows/README.md): the same
app, ported rather than rewritten, in C# on .NET 10 with a WinUI 3 interface.
Hold **Right Ctrl** (Windows has no `fn` key), speak, let go.

**Not ready to install yet.** Every push builds it on Windows in CI, but it
has not yet been tried by hand on a Windows PC. What exists today:

- All of the app's logic (sessions, the hotkey, Gemini and OpenAI
  transcription, the tone pass, History, retries, crash recovery, the
  Dictionary), tested and checked against the Mac app's behaviour by shared
  test vectors.
- The Windows layer (keyboard hook, microphone, typing and pasting, Credential
  Manager for keys) and a command-line harness that runs the whole pipeline
  without a UI.
- The app itself: a tray icon, the pill (on the monitor you are typing on),
  Settings, History, sounds, and starting at sign-in. It is packaged as an
  unsigned 7.6 MB MSIX that uses the shared Windows App Runtime.

Next come a guided first-run setup, the Dictionary editor and a signed
installer. Developers can follow along in [windows/README.md](windows/README.md).

## 🩺 Troubleshooting

<details>
<summary><b>It stopped typing, and only shows "Copied — press ⌘V"</b></summary>

<br>

WhisperJot has lost its Accessibility permission. Ad-hoc builds (no
certificate, or `./macos/scripts/build.sh` on its own) look like a new app to macOS
after every rebuild, even though the switch in System Settings still looks
on. Install with `./macos/scripts/install.sh` and a signing certificate so the
permission survives updates, keep a single copy of the app, then reset and
grant it again:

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
| `shared/` | What both apps read: test vectors that keep the two in step, and the app's identity |
| `docs/` | Privacy, releasing, and design notes |

The Xcode project is generated from `macos/project.yml`; never edit the
`.xcodeproj`. Contributors and coding agents: start with
[AGENTS.md](AGENTS.md).

## 🙏 Credits

WhisperJot is built on [**Jot**](https://github.com/google-gemini/jot-gemini-transcribe-macOS)
by [Ammaar Reshi](https://x.com/ammaar) (© 2026 Google LLC). On-device
transcription uses [NVIDIA Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)
(CC-BY-4.0) through [FluidAudio](https://github.com/FluidInference/FluidAudio).
Neither app is an official Google product.

Licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<div align="center">
<br>
<sub>Made with 🎙️ on a Mac</sub>
</div>
