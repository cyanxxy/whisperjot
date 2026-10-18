# Third-party notices

## Fonts

### Google Sans Flex
- File: `App/Resources/Fonts/GoogleSansFlex/GoogleSansFlex-Regular.ttf` (variable font)
- Copyright: Google LLC / Font Bureau (David Berlow)
- License: SIL Open Font License 1.1 — see `App/Resources/Fonts/GoogleSansFlex/OFL-GoogleSansFlex.txt`
- Source: served via Google Fonts (fonts.google.com/specimen/Google+Sans+Flex); binary
  pinned in-repo. The font is used unmodified (the OFL Reserved Font Name clause
  requires renaming if modified).

### Google Sans Code
- File: `App/Resources/Fonts/GoogleSansCode/GoogleSansCode-VF.ttf` (variable font, v7.001)
- Copyright: Google LLC
- License: SIL Open Font License 1.1 — see `App/Resources/Fonts/GoogleSansCode/OFL-GoogleSansCode.txt`
- Source: github.com/googlefonts/googlesans-code (release v7.001), unmodified.

## Sounds

None — no third-party audio ships in this app. The earcons are original works,
synthesized from scratch by `scripts/generate-earcons.py` (sine fundamentals plus
soft harmonics; no samples, no recorded material) and covered by this
repository's Apache 2.0 license. See `App/Resources/Sounds/ATTRIBUTION.md`.

## Swift packages

| Package | License |
|---|---|
| [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) (sindresorhus) | MIT |
| [Sauce](https://github.com/Clipy/Sauce) (Clipy) | MIT |
| [GRDB.swift](https://github.com/groue/GRDB.swift) (Gwendal Roué) | MIT |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) (FluidInference) | Apache 2.0 |
| [Sparkle](https://github.com/sparkle-project/Sparkle) (from M8) | Sparkle License (permissive, MIT-style) |

## On-device models

Not bundled: downloaded from Hugging Face only when the user clicks Download in
Settings or setup, and stored in `~/Library/Application Support/FluidAudio`.

| Model | Origin | License |
|---|---|---|
| [Parakeet TDT 0.6B v3 (Core ML)](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml) | NVIDIA `nvidia/parakeet-tdt-0.6b-v3`, converted by FluidInference | CC-BY-4.0 |
| [Parakeet Ultra (Core ML)](https://huggingface.co/FluidInference/parakeet-ultra-coreml) | Moondream's post-training of Parakeet v3 | CC-BY-4.0 |
| [Phonon-2 (Core ML)](https://huggingface.co/FluidInference/phonon-2-coreml) | Fermion Research's retraining of Parakeet v3 | CC-BY-4.0 |

## Trademarks

"Google", the Google logo, the Gemini spark, and related marks are trademarks of
Google LLC. This repository ships no Google logo assets; the app icon and menu bar
glyph are original works.
