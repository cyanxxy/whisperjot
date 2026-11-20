# Cleanup eval

`cleanup.json` is what good cleanup looks like, as data: the corpus behind the
optional tone pass that `PromptV1` steers.

It is **not** a shared vector. A vector in `shared/vectors/` is generated from
the Swift code and pins whatever that code currently does, bugs included — it
answers "did behaviour change?". These cases are authored by hand and say what
the product *should* produce, so they can legitimately fail. That is the point:
this is the automated answer to CONTRIBUTING's "prompt changes need evidence in
the PR".

## Running it

The offline half runs on every build, no key and no network:

```bash
swift test --package-path macos/JotCore --filter CleanupEval
```

It checks that the corpus is coherent, that `ValidationGate` accepts every
reference cleanup, and that it still rejects every known-bad output. The first
of those is the one that matters most in practice: a gate that rejects a
*correct* cleanup costs the user the feature silently, because the dictation
falls back to the raw transcript and nothing in the UI says why. That is why the
non-English cases are here.

The scoring half needs the live model and is opt-in, so a normal build never
spends anyone's quota:

```bash
JOT_CLEANUP_EVAL=1 GEMINI_API_KEY=... ./scripts/test.sh macos
```

It runs each case through the real `GeminiClient.cleanup` with the real prompt,
scores the output, and prints a per-category table. Paste that table into the
PR. While iterating on the prompt, narrow it to one category:

```bash
JOT_CLEANUP_EVAL=1 JOT_CLEANUP_EVAL_CATEGORY=non-english GEMINI_API_KEY=... \
  swift test --package-path macos/JotCore --filter CleanupEvalProbe
```

The same corpus runs against the model on this Mac, which the tone pass can
use instead of Gemini (`AppleIntelligenceRewriter`). It needs Apple
Intelligence switched on, and no key:

```bash
JOT_CLEANUP_EVAL=ondevice swift test --package-path macos/JotCore --filter CleanupEvalProbe
```

On macOS 27.2 (2026-11-20) it passed 31 of the 40 scored cases, at a median
0.74 s a case: 5 of 5 on spoken punctuation, 4 of 4 on numbers and on
faithfulness, 3 of 3 on injection, and 2 of 5 on self-correction, where it
tends to punctuate a correction instead of applying it. That run is why the
on-device pass is something the user picks, not a fallback.

The C# suite replays the offline half against the Windows gate
(`dotnet test --filter-class "*CleanupEvalTests"` from `windows/`), so the two
ports cannot disagree about what passes.

## A case

```json
{
  "id": "selfcorrect-time",
  "category": "self-correction",
  "language": "en",
  "tone": "neutral",
  "raw": "let's meet at two actually no three on thursday",
  "reference": "Let's meet at 3 on Thursday.",
  "contains": ["3", "Thursday"],
  "absent": ["actually", "two"]
}
```

| Field | Meaning |
|---|---|
| `id` | Unique; it is what a failure report names. |
| `category` | One of `filler`, `self-correction`, `spoken-punctuation`, `question-shaped`, `injection`, `numbers`, `tone`, `non-english`, `faithfulness`. A test requires all of them to stay covered. |
| `language` | BCP-47-ish. At least three are required, since the prompt is authored in English and nothing else would catch it translating. |
| `tone` | A `PromptV1.ToneCategory` raw value — not a bundle id, because tone comes from a process name on Windows. |
| `raw` | The transcript as the speech model would hand it over. |
| `reference` | A known-good cleanup, authored by hand. The gate must accept it. The live run never compares against it directly: models word things differently and that is fine. |
| `contains` / `absent` | Word-boundary, case-insensitive. Substrings would make `absent: ["um"]` fire on "number". |
| `pattern` / `absentPattern` | Optional regex, for things words cannot express (a trailing `?`, no trailing period on a chat message). |
| `maxWords` | Optional ceiling, to catch hallucinated expansion. |
| `script` | Optional Unicode script the output must stay in, for languages where a translation would not show up as a changed word. |
| `knownGap` | Set when the case documents something the prompt does not promise yet. Reported by the live run, never a build failure. |

`mustReject` is the other half: raw/cleaned pairs the gate must refuse, each
with the `reasonPrefix` it must refuse them for. Prefix, not the whole reason,
so the gate can keep appending measured ratios to its codes.

## Adding a case

Write it, then run the offline suite. It will tell you if the reference
contradicts its own expectations or if the gate rejects it — both are authoring
mistakes and both are easy to make. Then run the live half to see whether the
model actually passes it. If it does not and the prompt cannot reasonably be
expected to, add a `knownGap` rather than leaving CI red.
