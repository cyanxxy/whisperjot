# Privacy

## The promise

Your voice goes from your Mac directly to Google's Gemini API, using your own API
key — or, only if you choose it in Settings → Transcription, to another
service with your own key for it, or nowhere at all with the on-device Parakeet
model. There is no middleman server, no account, no analytics, no telemetry.
Everything else stays on your Mac. The code is open — verify all of this.

The app does not check for updates unless you turn that on. See
[Updates](#updates).

## What leaves your machine (the complete list)

1. **The audio of each dictation** (FLAC-compressed), sent to
   `generativelanguage.googleapis.com` — the only network host this app talks to
   by default (unless you switch services, click Download for an on-device
   model, or turn on update checks). If you switch the transcription service in
   Settings → Transcription, the audio goes instead to that one service, and
   Google receives no audio:

   | Service | Host |
   |---|---|
   | Meta Muse Voice Transcribe | `api.meta.ai` |
   | Microsoft MAI-Transcribe-2.5 (and MAI-Transcribe-2-Streaming for Live) | your own Azure resource: `<name>.cognitiveservices.azure.com`, `<name>.services.ai.azure.com` |
   | ElevenLabs Scribe v3 | `api.elevenlabs.io` |
   | OpenAI GPT-Transcribe | `api.openai.com` |
   | xAI Grok Voice Transcribe 2.0 | `api.x.ai` |
   | OpenRouter (Gemini 3.5 Transcribe, MAI-Transcribe-2.5, GPT-Transcribe, Muse Voice Transcribe or Grok STT 2.0) | `openrouter.ai`, which forwards the audio to the company serving the model you pick (Google, Microsoft, OpenAI, Meta or xAI; whichever serves it, for a model you type in Advanced). Your OpenRouter account's privacy settings — training, retention, zero data retention — decide which of them may receive it; WhisperJot sends no routing preferences of its own. Settings → Transcription also reads OpenRouter's public model list from `openrouter.ai`, without your key, to fill its model picker. |
   | NVIDIA Parakeet TDT 0.6B v3 (or its Ultra build) | none — it runs on this Mac. The one-time model download (480–630 MB, by model) comes from `huggingface.co`, when you click Download. Letting the Dictionary guide the model fetches one more file from there, also only when you ask. |
   | Apple Speech | none — it runs on this Mac, on models macOS owns. WhisperJot downloads nothing: asking for a language hands the request to macOS, which fetches it the same way system Dictation does. |
   | A local GGUF model (Whisper, Qwen3-ASR, SenseVoice, GigaAM) | none — it runs on this Mac. The one-time model download comes from `huggingface.co` and its download CDN, when you click Download. |

   Live transcription streams to the chosen service's own streaming API
   (Gemini, Microsoft or xAI) and is off for the others. Parakeet streams too,
   but entirely on this Mac — nothing leaves it either way.

   The optional speech check that decides whether a recording holds any speech
   at all runs on this Mac on Silero VAD (~1.2 MB), downloaded once from
   `huggingface.co` only when you click Download in Settings → Dictation. Until
   downloaded, nothing is fetched and no recording is dropped by it. Once
   installed, for uploads a recording it judges silent reaches no service at
   all; for live streaming, it runs when you finish speaking so background noise
   isn't typed as a hallucination.

   The service you chose when you started dictating handles that recording,
   including the live stream and any upload if the stream fails. Changing
   services while you speak takes effect on the next dictation.

   Automatic retries and crash recovery can send audio only to the original
   service. A recording made for an on-device model never uploads on its own. Pressing
   **Retry** in History sends that recording to the service selected when you
   pressed the button. If that request fails, automatic retries still wait for
   the original service. Older recordings without a saved service use the
   service selected when the request starts.
2. **Your dictionary terms**, alongside that audio. The transcription model uses
   them to bias what it hears, which is why names and jargon come out spelled
   right as you speak rather than being corrected afterwards. Only the correct
   spellings are sent — never the misspellings you record. They ride on every
   dictation, including with Smart transcription off. Words WhisperJot learned from
   your edits (below) are dictionary terms like any other and travel the same
   way — that is the only way they ever leave the Mac.
   *Only if* "Use words on screen" is on (off by default), up to 30 names and
   terms picked from the window you're dictating into travel with that one
   dictation the same way — see [Words on screen](#words-on-screen).
   The **languages you speak**, if you choose any in Settings → Transcription,
   go with the audio too, as language codes, to the services that take them
   (Gemini when it transcribes word for word, OpenAI, and ElevenLabs, xAI and
   OpenRouter when you chose exactly one).
3. **The formatting prompt**, *only if* "Match tone to the app you're in" is on
   in Settings → Dictation — off by default. It contains the transcript being
   formatted, the formatting rules, a coarse tone category derived from the
   frontmost app's *category* (e.g. "chat message"), your dictionary terms, and
   (only if "Use words on screen" is also on) the picked screen terms for that
   one dictation. With that setting off, your transcript text never leaves this
   Mac at all. Never window contents, never screenshots, never surrounding text.
   With another service transcribing, tone matching can run on this Mac
   instead (Settings → Dictation → **Tone matching runs on** → This Mac): the
   same prompt goes to Apple Intelligence's on-device model and nothing is
   sent anywhere. If that model is not available for a dictation, the
   transcript is inserted as it is; it is never sent to Gemini in its place.
4. **Your API keys**, each in the request header to its own company only — the
   Gemini key to Google, an ElevenLabs key to ElevenLabs, and so on. All are
   stored in the macOS Keychain, never in files or preferences. (The Azure
   resource *name* is a preference; it is not a secret.)

## What never leaves

- Your history database and stored recordings — audio and transcript text leave
  only as part of the requests above, never in bulk and never anywhere else
- Your dictionary as a file. Individual terms ride with the audio as described
  above, and your misspelling rules are included in the formatting prompt *only*
  when tone matching is on — with it off (the default) they never leave. The
  store itself, and everything you have not dictated against, stays on this Mac
- Which apps you use, when you dictate, or anything you type (the edit
  re-read below looks at a few characters around WhisperJot's own words, on this Mac,
  and keeps none of them)
- Keystrokes: the event tap watches your dictation key, plus — only while a
  dictation is active — Esc (cancel), Space (the hands-free gesture), and the
  *fact that* another key was pressed (the accidental-chord guard; which key it
  was is never examined beyond its keycode, never logged, never stored, never
  transmitted). When you're not dictating, other keys pass through untouched.
- Screenshots: never taken. The app contains no screen-capture code.
- Telemetry: there is none. No analytics SDK, no crash uploader, no phone-home.

## What's stored locally, and your controls

- One folder per dictation (`~/Library/Application Support/WhisperJot/recordings/`):
  crash-safe audio, transcript, metadata — this is what makes Retry and recovery work.
- Settings → Privacy & Storage: audio retention (24h / 7d / 30d / forever / never —
  "never" disables Retry, except that a recording the model could not finish is
  kept until you retry or delete it, because it holds the only copy of the words
  it is missing), plus one-click **Delete all history** (which also
  clears auto-learn memory).
- Delete moves each session out of `recordings` into the adjacent local
  `removed` folder before dropping its History row. The app erases the moved
  files immediately and retries any interrupted cleanup at the next launch.
  Delete all history spares the active recording.
- Esc marks the recording as cancelled before showing feedback. If the app
  closes before it can measure the final duration, the recording stays in
  History for manual Retry. Recovery never sends it automatically.
- Local files are protected by FileVault if enabled; they are not separately
  encrypted (stated honestly).

## Updates

A release downloaded from the project can update itself with
[Sparkle](https://sparkle-project.org). **Checking is off by default**; turn
it on in Settings → General → **Check for updates automatically**, or check
once with **Check for Updates…** in the menu. A copy you built from source
has no updater and neither control.

- A check is one request for a small file, the update feed, from the host
  shown under that switch (for project releases on GitHub, `github.com`). On,
  it happens about once a day.
- The request carries what any web request does (your IP address) and a
  user-agent naming the app and its version, for example
  `WhisperJot/0.1.0 Sparkle/2.10.1`. Nothing about you, your Mac, your
  settings or your dictations: Sparkle's optional system profile is not
  enabled in this app.
- If there is a newer version you are shown it and asked. Nothing is
  downloaded or installed before you agree; when you accept an update, Sparkle
  downloads the signed disk image from the release download host listed in the
  feed (for GitHub Releases, `github.com` and GitHub's release asset CDN,
  `release-assets.githubusercontent.com` / `objects.githubusercontent.com`) and
  installs it only if it carries the project's EdDSA signature.

## Learning from your edits

When you fix a word WhisperJot just typed — "kubernetes" to "Kubernetes", "Mansur" to
"Mansour" — WhisperJot can add it to your Dictionary so it comes out right next time.
This is **on by default**; turn it off in Settings → Dictation → **Learn words
from your edits**. Here is exactly what it does:

- Right after inserting, WhisperJot notes where the text went: the focused text field,
  the cursor position, and the 20 characters just before the inserted text.
- About 10 seconds later — and once more if your next dictation goes into the
  same field, within a few minutes — WhisperJot re-reads **only the text it inserted,
  plus 20 characters on each side**. It never reads the rest of the field,
  never looks at any other element, and never walks the app's interface. For
  the rare app that can't hand over just that range, WhisperJot reads a field only if
  it is known to be short (a few thousand characters), keeps the window, and
  discards the rest immediately.
- It never reads a password field, never reads while secure input is on, and
  gives up if the field is gone, belongs to another app, or the text moved.
- The comparison runs on your Mac. The re-read text is held in memory for that
  comparison and then dropped — never written to disk, never sent. What is
  kept is only the word pair itself ("mansur" → "Mansour"): as a dictionary entry
  once learned, or as a small count of corrections seen once (a spelling change
  must be seen twice before it is learned), stored next to your dictionary. The
  system log records that a word was learned, with the word itself redacted.
- Every learned word shows a ✨ in the Dictionary and a "Learned '…'" message
  with **Undo**. Undoing, or removing a ✨ word, also stops WhisperJot from learning
  it again until you allow it again in the Dictionary's skipped-words list.
- Some apps can't be re-read at all — terminals and other apps that draw their
  own text. There, open the dictation in History, click **Fix**, and correct
  it. The fixed text replaces the transcript in History, and the corrected
  words are learned the same way, on this Mac, from that one fix.

## Words on screen

**Off by default**; turn it on in Settings → Dictation → **Use words on
screen**. It helps where learning can't: a terminal running a coding agent
shows the file and project names you're about to say. Here is exactly what it
does:

- When you start a dictation, WhisperJot reads the focused window's title and
  the text on screen in the focused element of the app you're dictating into —
  at most 6,000 characters, and nothing from any other window or app. It never
  reads a password field and never reads while secure input is on.
- On your Mac, it picks up to 30 names and terms from that text: capitalised
  names, identifiers like `snake_case` or `CamelCase`, and unusual words seen
  more than once. Everyday words are skipped, and so is anything that could be
  a secret or personal data: tokens with long runs of digits (keys, hashes,
  IDs), digit-less secrets and auth headers, links, bare domains, and email
  addresses.
- Those terms — never the text they came from — are sent with that one
  dictation to your transcription service (and to Gemini's formatting prompt if
  Gemini tone matching is also on), as vocabulary hints, the same way your
  dictionary terms are. With an on-device service and tone matching off (or on
  this Mac), nothing is sent at all.
- The screen text is held in memory only while the terms are picked, and the
  terms only for that dictation. Neither is written to disk or stored in
  History, and a retry later transcribes without them. The system log records
  only how many terms were found.

## Google's side of the wire

Your audio is governed by your own Gemini API terms with Google. As of writing,
paid-tier API usage is not used for model training; free-tier usage may be. That
relationship is yours — this app doesn't broker it. Review the
[Gemini API terms](https://ai.google.dev/gemini-api/terms).

With another service chosen, the same holds for that company: your audio and
dictionary terms are governed by your own agreement with it. Review its terms
before switching.

## Secure input

When a password field is focused (secure input), dictation refuses to start, and
a transcript in flight is held in History only — never inserted, never placed on
the clipboard.

## On Windows

The Windows app (in development) keeps every promise above. The hosts are the
same: the transcription service you chose, Gemini for the optional tone pass,
`huggingface.co` (and its download CDN) for an on-device model when you click
Download, and nothing else. Where Windows works differently:

- **On-device models** (Parakeet, Parakeet Ultra, Parakeet Unified English, Whisper, Qwen3-ASR, Cohere,
  SenseVoice, Granite, GigaAM, NB-Whisper, KB-Whisper, ivrit.ai) are GGUF files
  run by transcribe.cpp. Each is downloaded once, from a pinned commit, checked
  against its published SHA-256 before it is used, and stored in the app's data
  folder under `Models\GGUF`. The speech detector (Silero VAD, 1.2 MB) comes
  with the first one, or from its own button in Dictation. After that no audio,
  text or Dictionary term leaves the PC to transcribe. The download requests
  carry the app's name (no version) and the byte range they ask for, nothing
  about you.
- **A model file of your own** is copied into that folder and read there. It is
  never uploaded, and removing it leaves your original alone.
- **The speech detector** listens to a finished recording on this PC, whichever
  service transcribes, and a recording with nobody in it is dropped before
  anything is sent. It is off until it is downloaded, and a switch in Dictation.
- **Your graphics card.** Which one failed, or was slower than the processor, is
  remembered in `gpu-failures.json` in the data folder, and goes nowhere else.

- **API keys** are stored in Windows Credential Manager, encrypted by Windows
  with your logon credentials, never in files or settings. Unlike the macOS
  Keychain, Credential Manager has no per-app access list: any program running
  under your Windows account can read them.
- **Recordings and History** live in `%LOCALAPPDATA%\WhisperJot` (an installed
  app uses its package's local folder instead). They are local only and never
  roam with your profile.
- **The clipboard.** A transcript placed on the clipboard (for a paste, or as
  the "press Ctrl+V" fallback) is marked so that Windows clipboard history,
  the cloud clipboard and clipboard managers that honour the standard markers
  do not keep it. After a paste, your previous clipboard is put back.
- **Keystrokes.** A low-level keyboard hook replaces the macOS event tap and
  follows the same rules: it reacts to your dictation key, and only while a
  dictation is active to Esc, Space and the fact that another key was pressed.
  Your dictation key itself is always passed on to the app you are using.
- **Password fields.** Windows has no system-wide secure input, so the app asks
  UI Automation whether the focused field is a password field. If it is, the
  transcript is held in History only: not typed, not pasted, not put on the
  clipboard.

## Verify it

- Build from source (`./macos/scripts/build.sh`).
- Watch traffic with Little Snitch or `nettop` — you'll see exactly one host for
  transcription (the service you chose; none for Parakeet), plus Google for the
  optional tone pass when it runs on Gemini, plus the update feed if you
  switched update checks on.
- Read the prompt: it's a source file — note it governs only the optional tone pass; with that off, formatting happens inside Google's transcription model and there is no local prompt to read
  ([PromptV1.swift](../macos/JotCore/Sources/FormattingPipeline/PromptV1.swift)).
