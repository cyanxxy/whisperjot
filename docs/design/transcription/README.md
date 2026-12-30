# Transcription audit and TinyASR plan

**Mac implementation, 2026-12-30.** Audit baseline `fec7e480b8ecdd5f455a983fe11ccff77fb44659`.
The scope covers Gemini batch, Mac Live, Windows tone matching,
OpenRouter and Telegram TinyASR. The Mac changes cover the applicable
Gemini and OpenRouter fixes and T1–T6. The [Windows implementation](../windows/README.md)
covers buffered requests, destination selection, recovery and optional
tone matching. Live streaming and TinyASR remain outside the Windows build.
The specs below describe the original evidence and target behavior.
See [verification](../../../verification/transcription/README.md) for the offline checks.

Start with **where the recording goes** and **whether the answer is
complete**. For example, an OpenRouter settings edit can change the model
after encoding. A malformed Gemini reply can leave a plausible prefix
marked complete. The [reproductions](../../../verification/transcription/README.md)
show which cases ran and which assertions fail on this baseline.

| Spec | Decision | Evidence |
| --- | --- | --- |
| [Google Gemini, G1–G12](google.md) | Keep `gemini-transcribe-1` and `gemini-transcribe-live-1`. Protect the original text when cleanup or decoding is incomplete. | [Batch](https://aistudio.google.com/docs/transcribe), [Live](https://aistudio.google.com/docs/live-api/live-transcribe), [API errors](https://aistudio.google.com/docs/api-errors) |
| [OpenRouter, O1–O8](openrouter.md) | Keep `google/gemini-3.5-transcribe`. All five picker models were listed. Scribe v3 is a candidate for the picker. | [STT guide](https://openrouter.ai/docs/guides/overview/multimodal/stt), [public STT list](https://openrouter.ai/api/v1/audio/transcriptions/models) |
| [Telegram TinyASR, T1–T6](telegram.md) | Add a separate on-device decoder for recorded audio. Begin with one explicit language. Validate the paired speech detector and model before activation. | [Model card](https://huggingface.co/TelegramMessenger/TinyASR), [C interface](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/include/tinyasr.h), [38-pack inventory](packs.md) |

## Implementation groups

These are groups of related fixes. Some cover conditional risks and
product choices. A failing synthetic case establishes client behavior
for that input, without establishing how often it occurs in production.

| Order | Work | Condition for completion |
| --- | --- | --- |
| 1 | G6, G10–G12, O1, O2, O8 and T4. Bind the destination, validate credentials and protect private data. | Zero uploads to a different destination after a settings edit, a missing credential or a downgrade. One recorded model per actual decode. No server echoes in logs. |
| 2 | G1, G3–G5, G7 and OpenRouter response handling. Preserve words. | Broken replies cannot become silence or a complete prefix. Partial results retain audio. A rejected tone pass preserves the original and applies local replacements. |
| 3 | G2, G8, G9 and O3–O5. Control waits, quota recovery and repeat uploads. | Each retry has an eligible cause, remaining time and a permitted target. Media refusals stop after one upload. A cancelled request cannot deliver text. |
| 4 | O6 and O7. Separate valid names from synchronous model eligibility and show the actual selection. | Opening Settings or refreshing a catalog cannot silently replace a saved model. |
| 5 | T1–T3, T5 and T6. Package, install and run TinyASR after the routing checks in T4. | Both release architectures on Windows and the Apple silicon build pass the native and app checks. Enable only verified packs. |

## Shared implementation decisions

- **One selection per request.** Extend the existing `DictationContext` on
  both platforms. Capture a resolved provider and its applicable model,
  endpoint or local pack and language. Derive format, label, recovery
  eligibility and History from the same selection. Avoid separate settings
  reads in the encoder, decoder and result builder. Resolve credentials
  only at dispatch and stop if authorization changed.
- **Separate capture from manual Retry.** A new user-initiated retry
  captures today's choice. An automatic drain must still be authorized
  for the recorded target. Preserve existing legacy behavior where a
  previous build could not record the model. Never persist a key, query
  string, or raw server body in the new fields.
- **One retry decision per failure.** Classify the response before either
  transport or service retries. Keep any server deadline across layers.
  Distinguish engine retry time, a future queue eligibility time and the
  user action needed for billing. The current text of an error is not
  a stable field for these decisions.
- **One decoder boundary for TinyASR.** The current GGUF engine cannot read
  TZF. Reuse download and dictation policy while keeping format validation,
  native handles and unload logic specific to the decoder. Require explicit
  user opt-in for any Windows cleanup that could send local text to Gemini.

## What was checked

The audit compared both implementations, tests and vectors with vendor
documentation and public metadata. No authenticated cloud transcription
or paid API requests were made. Run the [offline checks](../../../verification/transcription/README.md)
for actual failures, negative controls and exact commands. Each numbered
section also gives acceptance cases for implementation. Keep the existing
shared vectors until changing the corresponding rule in Swift and C#.

The native Apple silicon probe loaded all 38 packs and checked the 100
pack/language pairs. The Swift tests cover the two pilot packs and
verify the final drain with a ten-minute synthetic English recording.
Windows Native AOT and multilingual accuracy remain open.
Google's published inline limits differ across guides. Keep the current
local cap until the endpoint-specific limit is established.
