# Mac 0.4 · Offline model loading

## L3 · A local dictation can start a model download · High

In 0.3.5, choose an installed Parakeet variant and let a component
disappear after the presence check, or let Core ML reject a damaged
bundle. [Prewarming and batch](../../../macos/JotCore/Sources/TranscriptionClient/Engines/ParakeetEngine.swift)
call `AsrModels.load`. [Dictionary boosting](../../../macos/JotCore/Sources/TranscriptionClient/Engines/ParakeetVocabulary.swift)
uses `CtcModels.load`. Both can reach [ModelHub](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/Download/ModelHub.swift#L85-L156),
which can remove files and [download replacements](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/Download/ModelHub.swift#L352-L375).
The [default allows network access](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/Download/HFClient.swift#L16).
This can contact Hugging Face without a click. No audio upload is
involved.

**Required behavior** (FluidAudio 0.18.5 source checked 2026-12-31)

- Only an explicit download action, including enabling Dictionary
  boosting, may fetch model files. Startup, prewarm,
  live and batch transcription, retries and recovery must load from the
  selected directory without fetching, purging or switching models.
  Keep explicit downloads available, including during another load.
  Avoid changing the process-wide `offlineMode` flag around requests.
- Repeat `AsrModels.modelsExist(at:version:)` and `CtcModels.modelsExist(at:)`
  at their respective load boundaries. [FluidAudio's layout check](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/Download/ModelCache.swift#L345-L386)
  catches missing programs, referenced weights and partial files before
  Core ML, which can crash on an incomplete bundle. An earlier check in
  Settings cannot guarantee the files still exist.
  Refuse an unexpected `CtcHead.mlmodelc` inside v3 or Ultra. The direct
  loader would open it even though the required files for these variants
  exclude it. Their optional word spotter has its own folder.
- Use [AsrModels.loadLocal](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/TDT/AsrModels.swift#L378-L432)
  for v3 and Ultra on the existing dedicated executor. Preserve the
  selected version, compute placement and mandatory vocabulary. This
  loader also checks that every token before the blank ID is present.
  Map a missing or unusable ASR model to `modelUnavailable`. Keep the
  recording for Retry and direct the user to Settings → Transcription.
  When a damaged installation still looks complete, remove it before
  choosing Download again. Preserve cancellation as cancellation.
- Use [CtcModels.loadDirect](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/CustomVocabulary/WordSpotting/CtcModels.swift#L69-L149)
  for the optional 110M word spotter. Keep its tokenizer in that folder.
  A [missing or unreadable tokenizer](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/ASR/Parakeet/SlidingWindow/CustomVocabulary/VocabularyBoostingSession.swift#L80-L111)
  or a spotter failure must permit plain local batch and live decoding
  without tripping the live circuit breaker.
- Gate the local [Silero loader](../../../macos/JotCore/Sources/TranscriptionClient/SpeechGate.swift)
  on the published [v6.2.1 bundle](https://huggingface.co/FluidInference/silero-vad-coreml/tree/main/silero-vad-unified-256ms-v6.2.1.mlmodelc)
  checked 2026-12-31. Require nonempty `coremldata.bin`, a complete
  [MIL program](https://huggingface.co/FluidInference/silero-vad-coreml/blob/main/silero-vad-unified-256ms-v6.2.1.mlmodelc/model.mil)
  ending in a closing brace and a nonempty file for every quoted
  `@model_path/` weight reference. The published graph references
  [weights/weight.bin](https://huggingface.co/FluidInference/silero-vad-coreml/tree/main/silero-vad-unified-256ms-v6.2.1.mlmodelc/weights).
  A partial file, missing program, malformed reference or missing weight
  means [undecided](speech.md) without invoking Core ML.

**Checks**

1. Exercise missing, partial and damaged synthetic caches, including
   absent or corrupt `tokenizer.json` and missing referenced weights. Preserve
   files and assert local error handling, plain fallback or undecided
   detection as appropriate. Reopen History after a failed ASR dictation
   and confirm the audio survives with no insertion or provider switch.
2. Compile the production loader calls against spies with no networking
   implementation. This avoids [HFClient's shared session and environment
   authentication](https://github.com/FluidInference/FluidAudio/blob/84f3724aa6fd7b53cb90360270acdf0276665fb4/Sources/FluidAudio/Shared/Download/HFClient.swift#L9-L43).
   No preferences, registry, proxy or process-wide flags may be changed.
   Model both variants, CTC and Silero across cache states and automatic versus
   explicit actions. Require zero automatic fetches and preserve the
   explicit download path. Replacing either local loader with its
   network-capable counterpart or removing any of the three layout checks
   must fail without real network access. Exercise the Silero gate on
   temporary bundles, including repeated references, a missing second
   weight and a truncated program. No synthetic model goes to Core ML.
3. Keep synthetic tests independent of real model weights. When available,
   replay installed variants and boosting separately. Record any untested
   model or device combinations before release.
