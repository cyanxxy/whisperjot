# Telegram TinyASR on Mac and Windows

**Implemented on Mac, 2026-12-30.** The baseline `fec7e480b8ecdd5f455a983fe11ccff77fb44659`
had no TinyASR decoder. The Mac app now supports [all 38 packs](packs.md)
through an optional native library. Windows remains a proposal.
For the first version, let users download a pack and select one language
for recorded dictation. Keep the current default service. Validate
English, Russian and Ukrainian in TZF3 and Persian in TZF7. Offer each
additional pack that passes the same checks. Live capture, TinyLID
auto-detection, TinyPar paragraphing and decoder vocabulary bias can
ship separately.

## T1 · Blocker · Build the right decoder

Both `macos/scripts/build-transcribe.sh` and
`windows/scripts/build-transcribe.ps1` pin transcribe.cpp 0.5.2.
Neither [that architecture list](https://github.com/handy-computer/transcribe.cpp/tree/af4ea6d44ebf23ab6b70b6d698b8bb50d2ec3982/src/arch)
nor [0.6.0](https://github.com/handy-computer/transcribe.cpp/tree/fcdf11ce393741db1bf7a84c9d3b6d74c6684866/src/arch)
includes TinyASR. [Upstream request 345](https://github.com/handy-computer/transcribe.cpp/issues/345)
is open. The official files contain TZF tensors. Adding them to
`GGUFCatalog` or upgrading the current GGUF engine cannot decode them.

Use [dkaraush/tinyasr](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84)
at `c2e03f26442ab2e4b9e14c3919a85eede2f86d84` independently on both
platforms. The [crate](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/Cargo.toml)
is Rust 2024 with zero third-party runtime dependencies (and its own
built-in Silero ONNX execution, so no external `onnxruntime` binary is
needed). Keep default `std`, enable `c-api`, and pin the compiler tested
for release. Fetch only the source and headers at build time. Leave the
1.35 GB of speech packs out of the build and installers.

- Package the static library and [C header](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/include/tinyasr.h)
  as an optional arm64 XCFramework in `macos/JotCore/Package.swift`.
  Gate the binding separately from `JOT_GGUF`.
- On Windows, produce a DLL per MSVC target with
  [Cargo](https://doc.rust-lang.org/cargo/commands/cargo-rustc.html#option-cargo-rustc---crate-type)
  `cargo rustc --release --lib --features c-api --crate-type cdylib`
  and the appropriate `--target` (`x86_64-pc-windows-msvc` /
  `aarch64-pc-windows-msvc`), preserving the Windows 10 1809 floor. Because
  TinyASR must work when GGUF (`build-transcribe.ps1`) is absent, do not
  depend on the GGUF build for the MSVC runtime. Deploy the matching
  MSVC CRT DLLs beside `tinyasr.dll` or test static CRT linkage. Require
  the library to free all its own allocations.
  Put `LibraryImport` bindings, UTF-8 paths and handle ownership in
  `WhisperJot.Platform.Windows`. Pass `size_t` as `nuint`. Keep policy,
  parsing and the fakeable runtime interface in Core.
- Record the revision and architecture beside each build. Reject stale
  artifacts in release scripts. The required C API returns
  `tinyasr_version() == 10`. An earlier version or missing symbols must
  make only this provider unavailable. Probe before offering a download.

**Checks.** The [offline C probe](../../../verification/transcription/tinyasr.sh)
built the library on Mac arm64 with Rust 1.96 and loaded the T2 pair of
packs. Both rejected NULL, an empty code, `en,ru` and `zz`. Both produced
no words for 16,001 zero samples. The following app checks remain to build.
With GGUF absent and TinyASR present, TinyASR is usable.
Reverse the pair and only GGUF is available of the two. With neither,
both source builds still work. Simulate versions 9, 10 and 11. Only 10
may call the loader. On Windows also test a missing DLL and wrong CPU
architecture. Run a real load on each release target before advertising it.

## T2 · Blocker · Install a pack and its speech detector together

The [model card](https://huggingface.co/TelegramMessenger/TinyASR/blob/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/README.md)
and [file metadata](https://huggingface.co/api/models/TelegramMessenger/TinyASR/revision/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239?blobs=true)
pin `TelegramMessenger/TinyASR` at
`0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239`. There are 38 INT4 packs,
30,111,631 to 39,728,127 compressed bytes each. The native loader
requires an **uncompressed** TZF and Silero ONNX pair. The Mac Core ML
speech gate and Windows `LocalModels.SpeechDetector` GGUF cannot supply
the ONNX file. The optional app speech gate remains independent.

The audit fetched these files from
`https://huggingface.co/TelegramMessenger/TinyASR/resolve/<revision>/models/<file>`,
checked lengths and SHA-256 against the LFS metadata, then measured
the expanded files. Hashes apply to exactly the bytes in the named row.

| File | Bytes | SHA-256 |
| --- | ---: | --- |
| `en-ru-uk.tzf.gz` | 33400935 | `5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53` |
| `en-ru-uk.tzf` (TZF3) | 38257705 | `78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69` |
| `fa.tzf.gz` | 35815690 | `88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f` |
| `fa.tzf` (TZF7) | 40114515 | `a80a02ad9ebf8d07b44ab748f7117a76406dab060b4db24d919095e4aab18d8e` |
| `silero_vad.onnx.gz` | 1936861 | `4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13` |
| `silero_vad.onnx` | 2204103 | `f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31` |

Extract the resumable byte transfer from `GGUFDownloader.install` and
`GgufDownloader.InstallAsync`. Keep GGUF validation separate. A compiled
catalog owns the pack ID, exact language codes, revision, relative paths
and both lengths and digests for every artifact. Fetch only on an explicit
download action through `ModelDownloads` (extend macOS `ModelDownloads`,
which currently uses a fixed enum with no `cancel` method, to support
per-pack tracking and cancellation matching Windows). Request identity HTTP
encoding and reject any non-identity `Content-Encoding` response. Resume
against compressed offsets. Verify before streaming decompression into
private staging files with a hard expanded size limit. Verify expanded
length and SHA-256 before promoting. Under `Models/TinyASR`, atomically
publish a receipt for the verified pair after a successful load and
language check. Keep the previous pair usable on failure. UI readiness
(`isInstalled`) checks the published receipt and file sizes without hashing
on the UI thread. Every new native load verifies the SHA-256 digests of
both the `.tzf` pack and `silero_vad.onnx` off-thread before calling
`tinyasr_load_file`. Serialize installs, removal and active loads. Delete
the shared VAD only after its last pack and active user are gone.

**Checks.** A first English install requests 35,337,796 bytes including
VAD. A subsequent Persian install requests only 35,815,690 bytes. Use
small synthetic gzip files and injected fetches for the regular suite.
Exercise interrupted range resume, a wrong 206 offset, a 200 full restart,
an equal-length substitution, a bad gzip trailer, one excess expanded
byte, cancellation between files and a crash before receipt publication.
None may replace a good pair with a bad one. Removing English preserves
Persian. A changed ONNX file fails verification before a new native load.

## T3 · High · Bind the pack and its exact language

The [language selector](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/lib.rs#L89-L112)
takes one code, even for a single-language pack. A bare prefix may select
the first variant. Reading the [TZF text settings](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/model.rs#L1421-L1440)
in [all 38 pinned file headers](packs.md) yielded 94 distinct codes, including dialects
and scripts. The card's 75 languages are a different count. File names
alone omit variants. Confirm every catalog list via `tinyasr_lang_count`
and `tinyasr_lang` before offering the pack.

Use one explicit pack and code picker. Region tags may suggest a choice
in Settings. Persist only the user-confirmed native code. Compare the
result of `tinyasr_file_lang` with that code. Keep the global
`SpokenLanguages` preference intact. Map the native choice to a script
for this request. Examples include Arabic script for `fa`, Chinese for
`zh-Hant` and `zh-Hans`, and Cyrillic for `ru` and `uk`. For an unlisted
or ambiguous script, use the permissive `SpokenLanguages.automatic`
check. Pass the request's predicate to `EngineTranscriptionService`.
Preserve manual Retry's bypass. An English preference must never discard
a Persian dictation.

| Input | Expected |
| --- | --- |
| `en-US`, `en-GB` with `en-ru-uk` | Suggest `en`. The same pack offers `ru`, `uk`. |
| `fa-IR` with `fa` | Suggest `fa`. Preserve the pack ID even though `en-fa` also contains `fa`. |
| `zh-TW`, `zh-CN` with `zh` | Suggest `zh-Hant`, `zh-Hans` respectively. |
| `sr-Latn`, `nb-NO` | Use the corresponding pack's exact `sr_latn`, `no-Bokmål` values. |
| `ku` | Ask for `ku-Kurmanji` or `ku-Sorani`. Never choose by file order. |
| Empty, automatic, `en,ru`, or `de` with `en-ru-uk` | Block creation, show language choices and keep the recording. |

## T4 · Blocker · Preserve local routing across upgrades and retries

Give TinyASR a distinct service ID `tinyasr` in both cores and History.
Wire `SettingsStore.TranscriptionProvider` (including `offered` gated by
runtime availability while keeping an already-selected choice visible),
`ProviderServices`, `SpokenLanguages.unheard`, `TranscriptionProviderInfo`,
`SettingsSnapshot`, `PrivacySummary` and `WhisperJotServices`.
It has no key, remote override, Live or Smart switch. Give it its own
runtime and installation readiness check. Windows currently ties local
readiness and `ChosenLocalModel` to GGUF. Separate those branches,
including prewarming and the picker. Show pack, exact language, bytes
still needed, progress, cancel, retry and remove in Settings and setup.
If an existing choice lacks the runtime, keep it visible and explain why.

**Downgrade hazard.** At `fec7e480`, already-shipped macOS
`SettingsStore.transcriptionProvider` reads an unknown preference as
Gemini, so a saved Gemini key could route a new recording to the cloud
after downgrade. On Windows, `TranscriptionProviderJsonConverter` already
rejects unknown IDs and blocks startup with zero sends, so Windows
`settings.json` stores `"transcriptionProvider": "tinyasr"` directly (no
sentinel encoding). For **macOS `UserDefaults` only**, encode the TinyASR
choice as the known local `gguf` provider plus a reserved `ggufModel`
value `tinyasr` outside `GGUFCatalog`. Older Mac builds then resolve
`.gguf` with no usable model and send nothing. Preserve any prior real
GGUF ID in a separate backup key for switching back. Keep this encoding
confined to macOS `SettingsStore` (both `transcriptionProvider` and
`onboardingProvider`, also accepting raw `"tinyasr"` on read and hiding the
sentinel from `ggufModel`). Treat a provider change as one operation
in Settings. Block new captures and automatic drains during the change.
Read back the effective choice before acknowledging it or notifying
observers. Separate preferences can persist independently. Test interrupted
writes and relaunch in addition to the successful sequence.

- When selecting TinyASR, save any prior real GGUF ID to the backup
  key. Stage the pack and language. Write `ggufModel = "tinyasr"`
  before `transcriptionProvider = "gguf"`. The opposite order can
  briefly select an installed GGUF model.
- When switching back to GGUF, write the chosen or restored GGUF ID.
  The provider preference is already `gguf`. For another service, write
  the explicitly chosen provider first, then restore or clear the GGUF ID.
- Before a change commits, the previous selection may still be stored.
  A partial or contradictory marker must block automatic dispatch in
  the new reader until resolved. Never report success with an incomplete
  selection. Older versions can only interpret the keys they know.

History and service dispatch always see `tinyasr` (keeping
`SessionMeta.currentSchemaVersion = 1` with optional bound pack/language
fields). Never rewrite an older row's owner to match a new preference.

**Checks.** Seed a valid fake Gemini key and an installed fake GGUF model,
select TinyASR, and replay the stored settings through both old readers.
The old Mac resolves `.gguf` with no model, the old Windows reader rejects
`"tinyasr"`, and neither sends audio. Test interrupted writes after every
step entering and leaving TinyASR, starting with both Gemini and GGUF.
Before commit, accept only the previous choice or a blocked state. After
commit, require the requested local pair or a blocked state, including
after a downgrade. Never infer a different provider. Round-trip a previous
GGUF selection.
Switch away during a download and verify completion cannot select a service
or drain its recordings under the new provider. Automatic recovery and
drains must respect `SessionMeta.mayGo` / `MayGoTo` and the row's bound
pack, revision and language (never silently transcribing a queued English recording
with a newly chosen Persian pack). Manual Retry may target the explicitly
selected service, pack and language under existing rules.

## T5 · High · Drain every word of a finished recording

Add `TinyASREngine` behind `TranscriptionEngine` and `ITranscriptionEngine`.
Bind provider, pack, revision and language at capture start. Carry them
through `DictationContext`, retries and optional `SessionMeta` recovery
fields (`currentSchemaVersion = 1` unchanged). Record the actual pack and
code in History (for example `tinyasr/<pack>/<lang>`, such as
`tinyasr/en-ru-uk/en`). In Swift bind through `forRequest()`. Windows must
also freeze the engine before encoding, since `EngineTranscriptionService`
reads `ModelId` after awaiting transcription. Retain existing Dictionary
replacements and local transcript hygiene.

1. Serialize native calls off the UI thread. Keep one model owner and one
   file handle per recording. Load verified files with `tinyasr_load_file`.
   Use `tinyasr_file_new` with the selected language and explicit beam 4
   (matching the library's `0` default probed by `verification/transcription/tinyasr.c`).
2. Feed mono 16 kHz Float32 samples in blocks of 16,000 samples plus
   the unpadded remainder. This keeps full blocks aligned with the
   [40 ms frame](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/file.rs#L89-L106).
   Share the capture conversion used by `GGUFEngine.samples` and
   `LocalModelEngine.Unpadded`. On Windows use the raw PCM path. Avoid
   Parakeet-specific padding.
3. After each `tinyasr_file_push`, drain `tinyasr_file_next` until NULL.
   Call `tinyasr_file_finish` once at EOF and drain again to NULL.
   Copy each borrowed UTF-8 JSON array before the next call.
   [The serializer](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/ffi.rs#L134-L153)
   adds optional `join:true` to suppress the preceding space. Preserve
   that rule both within one JSON array and across arrays (with no leading
   space if the first token carries `join:true`). An empty array is a valid
   piece. Malformed JSON, non-object elements, missing or non-string `text`
   and non-boolean `join` fail as `localModel` (T6). Use the final NULL
   after finish as the sole completion signal. In the [native replay](../../../verification/transcription/README.md#offline-runs),
   16,001 silent samples ended at 25/26 progress on all four languages.
   Requiring 100% would leave a complete recording waiting forever.
4. Free the file before freeing its model under success, error or
   cancellation. A synchronous native call owns its handles until it
   returns. Check cancellation and an internal deadline (leaving headroom
   before the outer `LocalEngine.run` / `WaitAsync` timeout, and using
   `max(deadline, duration + loadAllowance)` on CPU-bound Windows runs
   like `LocalModelEngine`) between calls so a deadline after validated
   words returns a partial prefix. Ignore late results after cancellation. Unload the idle model according to
   local model settings.

**Checks.** Input samples `[-32768, 0, 32767]` yield
`[-1, 0, 32767/32768]`. A scripted adapter returns the following sequence,
with NULL represented by JSON `null`. Expect exactly `你好 world!`
and a complete result only after the second drain.

```json
{
  "afterPush": [[{"text":"你","start":0,"end":0.1}], null],
  "afterFinish": [[], [{"text":"好","start":0.1,"end":0.2,"join":true}],
                  [{"text":"world!","start":0.2,"end":0.6}], null]
}
```

Repeat the same audio with the same block size. Compare text across
different block sizes, allowing timestamp differences. On one synthesized
English clip, 319-sample, 1,600-sample and whole-clip pushes gave the
same text but first-word end times varied between 0.20 and 0.24 seconds.
The [ten-minute fixture](../../../verification/transcription/speech.py) uses
16,000-sample blocks and four utterances. Require the first three before
finish and the last after finish. Two native runs on Apple silicon gave
identical words and timestamps.

Change pack or language during a delayed push. The recording and
History must keep the original selection. Cancel during the delay,
release it and assert one file free, zero late insertions and no model
free before the file. Test an idle unload racing the same call.

## T6 · High · Keep failures recoverable and private

- A missing or mismatched runtime, pack, VAD or language maps to
  `modelUnavailable`. Keep saved audio for a matching download or an
  explicit Retry. Schedule a drain only when the intended pair is ready.
- Null native handles after verified setup, malformed JSON, invalid UTF-8
  and deadlines before any words map to `localModel`. Keep the audio,
  mark a known-good prefix partial if decoding stopped early and never
  auto-submit it. A completed empty decode uses `emptyTranscript`.
  Cancellation follows the existing cancelled path. Preserve the original
  audio on failure. No error may cause a cloud fallback.
- Set `answersTheSameTwice` on both engines. Windows
  `EngineTranscriptionService` already skips `WithSilentRetryAsync` when
  `AnswersTheSameTwice` is true, whereas Swift `EngineTranscriptionService`
  still wraps `primary` in `EngineHTTP.withTransientRetry(..., retryLocalModel: true)`.
  Disable that immediate retry for TinyASR on macOS so an expired or failed
  run cannot enqueue a second decode.
- Windows `EngineTranscriptionService` can send local results to Gemini
  when tone matching is enabled. Disclose that separately in the picker
  and `docs/PRIVACY.md`. With it off, a fake transport must see zero
  requests on either platform during dictation or automatic recovery.
  With it explicitly enabled on Windows, only the documented cleanup
  request is allowed. No audio, keys or transcript text in diagnostics.

**Release checks.** Replay all cases in both cores with a fake clock,
fake native adapter, scripted downloads and temporary storage. Add the
Swift assertions first, generate shared vectors and replay them in xUnit.
Include an end-to-end interrupted decode with a trailing word and a
restart while its pack is missing. Require one terminal History outcome
and no network wait. Separately test the real pinned pair with silence,
short speech and long speech on macOS arm64 and Windows 10 1809 x64
and Arm64, including Native AOT packaging. Header inspection does not
establish device performance, accuracy or Windows loadability.
Verify every extra pack's expanded digest, languages and native load
before adding it to the shipped catalog.

Before distributing, add the [runtime license](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/LICENSE),
[model license](https://huggingface.co/TelegramMessenger/TinyASR/blob/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/LICENSE)
and [Silero MIT notice](https://github.com/snakers4/silero-vad/blob/446da2ad95fc90d67a3b12e12ea3f5410b9b3ec4/LICENSE)
to `THIRD_PARTY_NOTICES.md` and ship the license texts. The two TinyASR
pins declare Apache 2.0. Older GPL references predate the
[license change](https://github.com/dkaraush/tinyasr/commit/ded454fb883c967cbb970a866170ada4b7f85fc9).
Retain upstream attribution, including the Uzbek collaboration for that
pack. Update the README and release instructions with the build pins,
download flow and supported options. No Telegram service or account
is involved.
