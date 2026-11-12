# Windows port: fix plan

Checklist for the 90 findings of the 2026-11-10 audit, plus the Mac features
Windows lacks. Numbers in brackets are the audit's finding numbers. Tick a box
when the fix and its test are committed.

## Rules for every batch

- One batch is one small commit (or a few): the fix, its test, then
  `./scripts/test.sh` and `./scripts/build.sh windows` green before the tick.
- A rule both apps implement is changed in Swift first, vectors regenerated
  (`JOT_WRITE_VECTORS=1 swift test --package-path macos/JotCore --filter SharedVector`),
  then ported. Items marked **(Mac too)** have the same defect in the Swift code.
- Behaviour moves into Core before it is fixed, so the fix can be tested.
- Phases 1–7 fix behaviour with the current structure. The large refactors wait
  for phase 8, when tests pin what must not change.
- Anything marked **(PC)** can only be confirmed on a Windows machine; it is
  ticked in phase 10, not when the code lands.

## Decisions (taken 2026-11-11: the recommended option each time)

- [x] GGUF on Windows: delete the unwired code now and bring it back with the
      engine. [25]
- [x] The test MSIX is signed with a self-signed certificate made in CI and
      shipped beside the package. [4]
- [x] CI also runs on pushes to `whisperjot`. [85]
- [x] Localisation: drop the `x-generate` claim from the manifest for now. [83]
- [x] Learning without a lexicon: an ordinary-looking word needs two sightings
      before it becomes a rule; a word list later. [10]

## Phase 1: nothing the user typed or said is lost on disk

- [x] 1.1 One shared atomic-file writer (temp, flush to disk, rename) used by
      `SessionMetaFile` and `JsonDocumentFile`. [20] [49]
- [x] 1.2 `JsonDocumentFile` tells unreadable from corrupt: a failed read keeps
      the store read-only for that file and never overwrites it. [2]
- [x] 1.3 After a refused final `meta.json` write, Reindex does not take the
      words out of the index, writes them back into `meta.json`, and never-keep
      does not delete the audio until the file has them. Windows done; **Mac
      still to do.** [48]
- [x] 1.4 `SessionMeta.Read` reports a newer-build file it cannot decode (a
      higher schema version, or an unknown status) as Unrecognized, and Salvage
      never overwrites it; a newer file that still decodes is read, as the Mac
      does. Done on both,
      pinned by `shared/vectors/meta/newer-schema-undecodable.json` and
      `unknown-status.json`. [50] [21]
- [x] 1.5 Reindex upserts per folder as it reads and skips sessions started
      after launch. [51]
- [x] 1.6 Delete removes the folder first, then the row; a failed delete keeps
      the row and says so. [54]
- [x] 1.7 Only real corruption quarantines the index; busy, read-only and
      disk-full degrade without moving the file. [55]
- [x] 1.8 A `user_version` newer than this build drops and rebuilds the index. [56] [21]
- [x] 1.9 A failed discard writes a terminal status instead of leaving
      `recording`. [31]
- [x] 1.10 Audio deletion failures are logged; `RetentionPolicy` takes a logger. [59]
- [x] 1.11 Manual Retry tells "meta unreadable" from "audio gone". [60]
- [x] 1.12 Salvage takes the injected clock. (The folder name is local time
      and is already read with that date's offset, so DST is handled; only a
      change of time zone is unknowable from the name.) [61]
- [x] 1.13 One process per data folder: a lock file taken by the composition
      root, honoured by the headless harness (whose `key` command now uses only
      the secret store, so it works while the app runs). [52]

Mac follow-up from phase 1: 1.3 has the same defect in the Swift code and is
not fixed there yet.

## Phase 2: the words land where they should

- [x] 2.1 Before typing or pasting, wait for physically held modifiers to be
      released (bounded), decided in Core behind an `IKeyboardState` seam. **(PC)** [1]
- [x] 2.2 Lock, unlock, sleep and resume call `KeyboardHook.Refresh()`; locking
      ends a hands-free recording. **(PC)** [8] [45]
- [x] 2.3 The hook reinstall keeps keys the hook itself swallowed. **(PC)** [36]
- [x] 2.4 Intents, `ResetGrammar` and `SessionEnded` carry a press generation;
      a stale one is ignored. Swift first, vectors, then C#. **(Mac too)** [14] [29]
      A held press whose session ended goes inert, so a Space tap no longer
      locks a session that is gone; done on both, pinned by hotkey-grammar.json.
- [x] 2.5 Esc during Inserting passes through to the app. [34]
- [x] 2.6 A late password-field answer cancels in Finalizing and Transcribing. [30]
- [x] 2.7 `ClipboardPaster` drops the saved clipboard only after its own write
      succeeded. [32]
- [x] 2.8 A microphone start failure after an early release reports the real
      cause. [33]
- [x] 2.9 `StopEngineAsync` estimates from the session it is stopping. [35]
- [x] 2.10 Paste carries scan codes; terminals that do not paste on Ctrl+V get
      their own key or are typed into; `AppQuirks.IsTerminal` is used or removed. **(PC)** [38] [26]
- [x] 2.11 CRLF is normalised before chunking. [41]
- [x] 2.12 Store apps resolve to the real process behind ApplicationFrameHost. **(PC)** [40]
- [x] 2.13 A lost microphone is reopened with a short backoff; discontinuities
      are logged. **(PC)** [39]

Not yet run on a PC: 2.1, 2.2, 2.10 (paste keys and scan codes), 2.12 and
2.13 are Win32 behaviour that CI compiles but cannot exercise; they belong in
phase 10's checks.

## Phase 3: the user is told what happened

- [ ] 3.1 A coaching hint is scoped to the state it was set for; a failure
      shows its own message. Check whether `PillPresenter` is vector-pinned. [7]
- [ ] 3.2 `PillPresenter.Present` becomes pure; the silent-session count moves
      to the caller's state. [27]
- [ ] 3.3 `Drained`, `DrainBlocked`, `TranscriptionSucceeded` and
      `RecoveredLastDictation` get subscribers: a pill notice and a History
      refresh, as on the Mac. [9]
- [ ] 3.4 A History row presenter in Core: status label and retry eligibility
      for every status, with tests. Retry is offered on any row with audio. [71] [72] [17]
- [ ] 3.5 A quota wall parks queued rows until the quota day turns. **(Mac too)** [53]
- [ ] 3.6 Events are raised after the mutation is complete, and a throwing
      subscriber is caught and logged, in the coordinator and the retry queue. [22] [58]
- [ ] 3.7 Learning: an ordinary-looking word needs the chosen evidence before
      it becomes a rule. [10]

## Phase 4: transcription

- [ ] 4.1 An unregistered provider fails with `ModelUnavailable`; no fallback to
      Gemini. **(Mac: check)** [5]
- [ ] 4.2 IO and other non-transcription exceptions map to explicit kinds; the
      retry queue treats a missing master as permanent. [62]
- [ ] 4.3 `retryDelay` is compared as a number before any `TimeSpan` is made. [66]
- [ ] 4.4 HTTP status decides the error kind before the message text does. [70]
- [ ] 4.5 A continuation round's transport failure keeps the text already
      received; a truncated result is marked partial. **(Mac too)** [65]
- [ ] 4.6 One overall budget per dictation across retries; the first-byte and
      stall budgets are enforced or deleted. **(Mac too)** [64]
- [ ] 4.7 The vocabulary latch keys on what was rejected, and the engine path
      gets the same latch. **(Mac too)** [67]
- [ ] 4.8 `MetaEngine` rejects a non-WAV upload. [68]
- [ ] 4.9 The tone pass deadline scales with transcript length; an auth failure
      there is surfaced once. **(Mac too)** [69]
- [ ] 4.10 Gemini becomes an engine under one service class; `EngineHttp`
      honours `Retry-After`; the cleanup pass depends on an interface. [15]
- [ ] 4.11 Uploads stream from disk: FLAC encodes in blocks, multipart and
      base64 write to the request stream. [63]

## Phase 5: startup, shutdown and the owner thread

- [ ] 5.1 `StartAsync` returns once the hook is armed; recovery and the drain
      run in the background under a token that `DisposeAsync` cancels. [6] [43]
- [ ] 5.2 The retention sweep catches, logs and ends. [44]
- [ ] 5.3 `SerialSynchronizationContext` survives a throwing callback. [42]
- [ ] 5.4 Blocking work leaves the owner thread: History deletes, the upsert and
      purge after a session, `FileVersionInfo`. [24] [75]
- [ ] 5.5 The clipboard snapshot runs off the owner thread, skips synthesised
      formats and has a size and time limit. **(PC)** [37]
- [ ] 5.6 `SettingsStore.Changed` is raised in order, and UI subscribers
      marshal to the dispatcher. [57]
- [ ] 5.7 A session token reaches the probes, the insertion and
      `IAudioCapture.StopAsync`. [23]

## Phase 6: the app

- [ ] 6.1 Settings and the tray tooltip observe `Settings.Changed` and
      `Secrets.Changed`. [73] [74]
- [ ] 6.2 Key-save policy moves to Core with tests; a check in flight is tied
      to the service it was started for. [79] [17]
- [ ] 6.3 An unknown stored value shows as itself, never as the first option. [80]
- [ ] 6.4 Every async handler ends in a caught, logged, non-modal notice. [78]
- [ ] 6.5 The pill is a popup window sized from tokens; placement and DPI
      checked per monitor. **(PC)** [76]
- [ ] 6.6 The pill announces state changes to UI Automation; the star button
      has a name and a toggle state. [77]
- [ ] 6.7 A High Contrast theme dictionary; remaining literals become tokens;
      the pill title comes from `AppIdentity`. [81]
- [ ] 6.8 One version number for the package, the assembly and About. [82]
- [ ] 6.9 Localisation as decided above. [83]
- [ ] 6.10 The tray icon follows the session state and reloads on DPI change. [46]

## Phase 7: packaging, CI and docs

- [ ] 7.1 The manifest floor is 17763, with a test that keeps it equal to
      `WindowsMinVersion`; drop `Windows.Universal`. [3]
- [ ] 7.2 The CI package is signed as decided, with install steps in the README. [4]
- [ ] 7.3 CI runs the AOT headless harness (a `--self-test` that starts,
      builds the services and exits) and checks the package contents. [84]
- [ ] 7.4 A `WhisperJot.Platform.Windows.Tests` project that runs on the
      Windows runners: Credential Manager, clipboard round trip, the serial
      context. [84] [16]
- [ ] 7.5 CI triggers as decided. [85]
- [ ] 7.6 The SDK is pinned to a feature band. [86]
- [ ] 7.7 `THIRD_PARTY_NOTICES.md` lists transcribe.cpp, Silero VAD, the GGUF
      models and the word-spotting model. [87]
- [ ] 7.8 `docs/PRIVACY.md`: the Windows section says what Windows does today,
      names the log file and what survives an uninstall. [88]
- [ ] 7.9 README status table and link routing match the code. [89]
- [ ] 7.10 Mac: confirm whether the speech-check model downloads on first use;
      bundle it or correct the privacy doc. [90]
- [ ] 7.11 Remove unused `NativeMethods.txt` entries. [47]

## Phase 8: structure, once behaviour is pinned

- [ ] 8.1 A per-session object owns capture, token, noise estimator and meta;
      the coordinator keeps one reference. [11]
- [ ] 8.2 One session writer does "meta then index" for the coordinator, the
      retry queue and Salvage. [18]
- [ ] 8.3 `HistoryStore` splits into schema and migration, queries, and
      reindex and salvage. [19]
- [ ] 8.4 The composition root only wires; what it decided moves to Core. [16]
- [ ] 8.5 The engine seam takes the PCM master, so an on-device engine fits,
      and says whether it answers the same twice. [13]
- [ ] 8.6 GGUF as decided: deleted, or wired behind 8.5. [25]
- [ ] 8.7 A warm capture engine or pre-roll, so the first syllable is kept. **(PC)** [28]
- [ ] 8.8 The live-streaming seam (`ILiveTranscriber`, dialect, transport), or
      the unused live settings are removed until it is built. [12]

## Phase 9: Mac features Windows lacks

- [ ] 9.1 Microphone picker.
- [ ] 9.2 Paste Last Transcript.
- [ ] 9.3 Tray menu: Start Hands-Free, the status line, About.
- [ ] 9.4 Skip recordings with no speech.
- [ ] 9.5 History: needs-attention group, Discard All, row detail.
- [ ] 9.6 The pill's correction view.
- [ ] 9.7 Already on the README's list and unchanged by this plan: guided
      first-run setup, live streaming and live text, Parakeet, words on screen,
      learning from other apps, a lexicon.

## Phase 10: on a Windows PC

- [ ] 10.1 Headless harness: save a key, dictate into Notepad.
- [ ] 10.2 Install the signed package on Windows 11 and on Windows 10.
- [ ] 10.3 Dictate with each key choice while the key is still held at
      insertion, and press again during transcription. [1]
- [ ] 10.4 Hold a combo past 30 s; lock, UAC and sleep mid-recording. [8] [36] [45]
- [ ] 10.5 Insert into Chrome, VS Code, Word, Windows Terminal, PuTTY, Remote
      Desktop, a Store app and an elevated window. [38] [40]
- [ ] 10.6 Paste path with an Excel range and a 4K screenshot on the clipboard. [37]
- [ ] 10.7 Unplug the microphone mid-sentence; a Bluetooth headset from cold. [39] [28]
- [ ] 10.8 The pill on two monitors at different scales; Narrator; a contrast
      theme. [76] [77] [81]
- [ ] 10.9 Kill the app mid-recording and mid-upload, then relaunch offline.
- [ ] 10.10 Arm64: repeat 10.1 to 10.3.
