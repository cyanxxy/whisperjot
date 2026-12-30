# TinyASR pack and language inventory

Use this list to review the [pack picker and download plan](telegram.md#t3--high--bind-the-pack-and-its-exact-language).
It describes the [2026-12-30 snapshot](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models).
The Mac [catalog](../../../macos/JotCore/Sources/TranscriptionClient/TinyASR/TinyASRCatalog.swift) pins each pair of compressed and expanded files.

All 38 packs together contain 94 distinct choices when scripts and dialects
are counted separately. The [model card](https://huggingface.co/TelegramMessenger/TinyASR/blob/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/README.md)
counts 75 languages. Some codes occur in multiple packs. Keep the pack
ID with the language. For example, the `uz` file includes English, and
`fa` and `en-fa` are different models for Persian.

The byte counts are compressed sizes from the [file metadata](https://huggingface.co/api/models/TelegramMessenger/TinyASR/revision/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239?blobs=true).
Add 1,936,861 bytes on the first download for the shared Silero detector.
The file for each row is `models/<pack>.tzf.gz`.

| Pack | Format | Download bytes | Native language codes in file order |
| --- | --- | ---: | --- |
| `am` | TZF7 | 36,730,123 | `am` |
| `ar` | TZF7 | 31,288,180 | `ar`, `ar-EG`, `ar-Levantine`, `ar-Gulf`, `ar-IQ`, `ar-MA`, `ar-DZ`, `ar-TN`, `ar-LY`, `ar-SD`, `ar-YE`, `ar-MR` |
| `be` | TZF7 | 36,771,925 | `be` |
| `bg-sr-hr-bs-sl-mk` | TZF7 | 36,792,910 | `bg`, `sr`, `sr_latn`, `hr`, `bs`, `sl`, `mk` |
| `bn` | TZF7 | 35,834,382 | `bn` |
| `el` | TZF7 | 35,845,004 | `el` |
| `en-es-it-pt` | TZF3 | 32,201,841 | `en`, `es`, `it`, `pt` |
| `en-fa` | TZF3 | 30,111,631 | `en`, `fa` |
| `en-km` | TZF3 | 30,127,841 | `en`, `km` |
| `en-ru-uk` | TZF3 | 33,400,935 | `en`, `ru`, `uk` |
| `fa` | TZF7 | 35,815,690 | `fa` |
| `fr-de` | TZF5 | 32,274,593 | `fr`, `de` |
| `gu-bn-pa-si-or-as` | TZF7 | 38,290,793 | `gu`, `bn`, `pa`, `si`, `or`, `as` |
| `he` | TZF7 | 37,799,563 | `he` |
| `hi-mr-ur` | TZF6 | 31,845,582 | `hi`, `hi-Deva`, `mr`, `mr-Deva`, `ur` |
| `hu-fi-et` | TZF7 | 37,774,766 | `hu`, `fi`, `et` |
| `id-ms` | TZF4 | 31,307,736 | `id`, `ms` |
| `ja` | TZF7 | 38,764,152 | `ja`, `ja-Hira`, `ja-Kana` |
| `ka-hy` | TZF7 | 36,813,389 | `ka`, `hy` |
| `kk-ky` | TZF7 | 37,766,858 | `kk`, `ky` |
| `ko` | TZF7 | 37,771,646 | `ko` |
| `ku` | TZF7 | 36,787,158 | `ku-Kurmanji`, `ku-Sorani` |
| `lt-lv` | TZF7 | 36,807,639 | `lt`, `lv` |
| `mn` | TZF7 | 36,715,471 | `mn` |
| `my` | TZF7 | 35,838,550 | `my` |
| `nl-sv-no-da-is-af` | TZF7 | 38,278,216 | `nl`, `sv`, `no-Bokmål`, `no-Nynorsk`, `da`, `is`, `af` |
| `pl-cs-sk` | TZF6 | 31,813,763 | `pl`, `cs`, `sk` |
| `ro-sq` | TZF7 | 36,809,390 | `ro`, `sq` |
| `ta-te-kn-ml` | TZF7 | 38,749,394 | `ta`, `te`, `kn`, `ml` |
| `tg` | TZF7 | 36,742,394 | `tg` |
| `th-lo` | TZF7 | 36,804,870 | `th`, `lo` |
| `tk` | TZF7 | 36,778,359 | `tk` |
| `tr-az` | TZF4 | 31,313,496 | `tr`, `az` |
| `tt-ba` | TZF7 | 37,754,681 | `tt`, `ba` |
| `uz` | TZF3 | 34,192,838 | `en`, `uz-Latn`, `uz-Latin-Russian`, `uz-Cyrl` |
| `vi` | TZF7 | 36,794,068 | `vi` |
| `yue` | TZF7 | 39,728,127 | `yue` |
| `zh` | TZF6 | 37,248,428 | `zh-Hans`, `zh-Hant` |

## How to verify

Read the four-byte magic and the integer `n_langs` setting in each
decompressed header. Compare the ordered `lang.0` through `lang.(n_langs-1)`
strings with the table. Use the pinned decoder's
[language reader](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/model.rs#L1421-L1440)
as the interpretation of these fields. Preserve exact Unicode and
punctuation. The prefix match in the [native selector](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/lib.rs#L89-L112)
can silently choose a variant for a bare language.

The initial audit inspected the first 16,384 compressed bytes per pack.
The Mac implementation check then downloaded all 38 files, verified their
sizes and LFS digests, measured the expanded digests and loaded each pack
with the pinned detector. All 100 pack/language pairs selected the expected
native language and returned no words on 16,001 zeros. That establishes
compatibility with the decoder. Accuracy requires separate speech tests.
