# Mac 0.4 · Screen hints and learning

These are source traces from 0.3.5 (`be40869`). Use synthetic windows,
scripted field readers and isolated evidence stores. Save and restore
the test host's `dictionaryEntries`, `useScreenContext` and other changed
defaults. Both fixes concern Mac-only readers. Shared rules stay intact.

## V1 · A credential value can become a screen hint · High

With **Use words on screen** enabled, put `API_KEY = FixtureSecretWord`
in the focused editor. [ScreenVocabulary.scrubbed](../../../macos/JotCore/Sources/Learning/ScreenVocabulary.swift)
splits on whitespace before looking for assignments. The value survives
as a mixed-case identifier, bypasses the spelling filter and can enter
both the live and batch request. The same path accepts
`{"token":"FixtureSecretWord"}` and `Authorization:Bearer FixtureSecretWord`.

**Required behavior**

- Recognize secret assignments and headers before splitting values into
  words. Cover the existing secret-name families, case variants, quoted
  keys, `=` and `:` with or without surrounding whitespace, Bearer and
  Basic schemes, and quoted values containing spaces or escaped quotes.
  Start tracking quotes only at a recognized value. A clipped leading
  quote or an apostrophe in prose must not hide a later assignment.
  Discard an unclosed value through the end of its line.
- Check the entire field label on the same line. Accept Markdown emphasis
  and code spans, parenthesized or bracketed labels, quoted environment
  subscripts such as `os.environ["API_KEY"]` and secret containers such as
  `tokens["github"]`. Consume compound operators (`+=`, `:=`, `=>`, `==`)
  and the assigned value of a typed declaration such as
  `let apiToken: String = "FixtureSecretWord"`. Follow compound types
  through the assignment on the same line, including unions,
  intersections, `any Secret` and nested generics with commas. Allow
  separate type words only after a modifier, `|`, `&`, `->` or inside
  balanced type arguments. Stop at an auth scheme, a new identifier
  without a connector, a field boundary or a newline. In
  `token: AcmeSecret project=SafeTerm` and
  `Authorization: Bearer AcmeSecret other=SafeTerm`, keep `SafeTerm`
  and drop `AcmeSecret`.
- When a colon is inside a quoted label, protect the following value,
  including a comma-separated logging argument such as
  `console.log("token:", "AcmeStaging")`. A quote after a colon closes
  a label only when the matching quote opened that label and has yet
  to close. A quoted label with no value ends at a newline, `)`, `}`,
  `]` or `;`. Preserve the next identifier in `console.log("token:"); SafeTerm`.
  Consume exactly one value for quoted or unquoted object keys, including
  `{"token:":"AcmeSecret","app":"SafeTerm"}`. Keep the safe property.
- An apostrophe inside a word or the end of a previous value cannot
  open a quoted label. In `user's token: 'FirstPiece SecondPiece'` and
  `note="done " token:"FirstPiece SecondPiece"`, protect every word
  through the matching quote or the end of the line. A complete preceding
  value still permits a separate padded label such as `" API key: "`.
  Check adjacent values, clipped quotes, punctuation and ordinary prose
  through hint selection and the serialized requests.
- A bare header ending in `:` or a scheme alone protects the next value
  across line breaks, including the title separator. A bare `=` ends
  at the newline. Explicit `""` or `''` consumes no following token.
  Keep `=` assignment names such as `API_KEY`, drop header and JSON keys
  marked by `:`, and preserve safe identifiers after a complete field.
  Keep existing URL, domain and email exclusions, Dictionary priority, the 6,000
  UTF-16 unit input limit, the 30-term output limit and the default off.
  Keep the raw excerpt and rejected terms out of logs and History.
- Explain the limit in [Privacy](../../PRIVACY.md#words-on-screen).
  Filtering recognizable formats cannot identify every free-standing
  password or a value whose label was outside the visible excerpt.

**Checks**

1. Enumerate at least four field names, two separators, all four
   combinations of space on either side and three value styles
   (bare, single-quoted, double-quoted). Add compact multi-field JSON,
   tabs, quoted headers, escaped quotes, split and empty fields, leading
   clipped quotes, prose apostrophes, a value clipped at 6,000 units
   and a URL with a secret parameter. Replay each decorated label and
   operator above, a colon followed by an assignment, and a typed field
   with no spaces. Cross compound annotations and quoted labels with
   quoted and bare values. Include standalone JSON, adjacent fields
   with their own equals signs and surrounding safe properties.
   For each fixture, the forbidden token set
   must be disjoint from ranked and selected hints. A safe control
   identifier must survive. Dropping every hint fails this check.
2. Feed synthetic text through the real collector or its ranking and
   filtering functions, then through the production vocabulary merge
   and inspect Gemini's `setup.inputAudioTranscription.customVocabulary`,
   `generation_config.transcription_config.custom_vocabulary` and the
   generic `sanitizedVocabulary`. Only safe terms arrive. Check insertion
   and saved words, with no excerpt or rejected fragment in `meta.json`
   or the History row. Inspect the count-only log. Keep the existing
   [reader probe](../../../verification/screen/mac.py) working.
3. Check a finite grammar against independently labeled values. Require
   counterexamples when each of spaced assignments, compact JSON,
   multiword and unclosed quotes is mishandled. Also reject a scanner
   that consumes only the first type word, mistakes a label's closing
   quote for the value opener or scans past an adjacent property. This bounded check
   makes no claim about arbitrary prose.

## V2 · One insertion can teach a spelling twice · Medium

Insert `call mansur then Mansur tomorrow`. At the timed read only the
second name is corrected to `Mansour`. At the next dictation both are
corrected. [EditLearner](../../../macos/JotCore/Sources/Learning/EditLearner.swift)
keeps the first correction for each evidence key. Its representative
changes from `Mansur` to `mansur`. [The watcher](../../../macos/JotCore/Sources/Learning/EditLearningCoordinator.swift)
compares the two original strings, while the evidence store increments
the same lowercased key twice. One insertion now rewrites future words.

**Required behavior**

Credit each evidence key at most once per captured insertion, including
overlapping timed and follow-up checks. Use the existing identity of
kind, lowercased original and case-sensitive replacement. Preserve
immediate casing fixes, explicit History fixes, refusals and the
two-insertion threshold for a spelling. No persisted format change.

**Checks**

For two occurrences, enumerate all four possible corrected-position
sets at each read, in both original casing orders (32 schedules).
Gate the timed read until the next dictation requests its follow-up.
Starting empty, expect one pending entry with count one if either read
sees the edit and none otherwise. No notice or Dictionary entry yet.
The next insertion with that edit promotes once with prior evidence,
or leaves one pending sighting without it. Exercise sequential reads,
decline, immediate casing followed by a manual toggle, explicit History
Fix and an existing evidence JSON round trip. Extend the
[evidence proof](../../../verification/evidence/prove.py) to compare
the two-read watcher with set union. Raw identity must fail on the
trace above.
