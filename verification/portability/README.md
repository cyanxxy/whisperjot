# Dictionary file portability

A Dictionary backup should preserve what the app types. An import that
reports success should still be there when the user reopens the app.
Four cases violate these expectations. The first two reproduce even on
the same platform with all rows present.

## A learned correction stops working

1. Learn `Apollo` with `Atlas` as its misheard form. Then learn the term
   `Atlas`. Give the first entry a star. Keep casing off for both.
2. Apply the Dictionary to `Atlas`. Both replacement engines return
   `Apollo`. The higher-ranked learned rule is eligible.
3. Export both rows and import them into an empty Dictionary. Apply the
   restored rules to `Atlas`. Both engines now return `Atlas`.

The [Swift store](../../macos/JotCore/Sources/Settings/DictionaryStore.swift)
and [Windows store](../../windows/src/WhisperJot.Core/Settings/DictionaryStore.cs)
export whether a **misspelling** was learned. They do not export whether
the **term** was learned. Import gives both terms CSV ownership. The
spelling-rule selector now treats `Atlas` as a user-supplied term and
protects it from the learned correction. The tests use the stores' actual
learning and starring operations, followed by the
[Swift](../../macos/JotCore/Sources/FormattingPipeline/ReplacementEngine.swift)
and [C#](../../windows/src/WhisperJot.Core/Formatting/ReplacementEngine.cs)
replacement engines. They do not simulate the edits that generated the
original learning evidence.

## Restoring a legacy phrase changes capitalization

An entry for `Silver Birch` with no stored casing setting leaves
`silver birch` alone. Its CSV casing field is blank. Both importers apply
the new-entry default for a multiword name, so the restored Dictionary
rewrites that input to `Silver Birch`. An explicit off setting survives.
This example uses the stored representation for an older entry. A blank
cell cannot distinguish an old entry from a new word without a preference.

## Two exported corrections can become one

Both sources accept the following pairs via their normal Add methods.
Each pair has separate misheard forms, `First` and `Second`. Each
destination imports one row and reports zero rows over the limit.

| Source | Exported terms | Destination behavior |
| --- | --- | --- |
| Windows | `Ångstrom` and `A` followed by U+030A and `ngstrom` | Swift's string equality treats the two spellings as canonically equivalent. |
| Mac | Greek sigma `σ` and final sigma `ς` | Windows ordinal case-insensitive comparison treats them as equal. |

The independent parser found both records and both corrections in each
file. Duplicate suppression on import drops the second correction. The
`leftOut` counter is designed for the 1,000-row cap and does not report
these collisions. This is a portability gap between two distinct equality
rules. The tests make no assumption that users want separate rows for all
Unicode variants.

## Windows can confirm an import that does not persist

Start with `Existing` in a temporary Dictionary. Create a directory at
the staging path `dictionary.json.tmp` to refuse the next atomic write.
Import `Apollo,Atlas`. The new correction immediately works and the
[Dictionary page](../../windows/src/WhisperJot.App/Pages/DictionaryPage.xaml.cs)
shows “Imported 1 word.” Reopen the store without another edit. Only
`Existing` is present. The same test with a writable staging path keeps
both words.

[JsonDocumentFile.Persist](../../windows/src/WhisperJot.Core/Settings/JsonDocumentFile.cs)
logs the failed write and leaves the new value active in memory. The
caller sees a count without a durability signal. The probe tests the
resulting feedback separately from the store. This case starts with a
readable Dictionary and differs from the [deferred edit issue](../startup/README.md).

## Evidence and bounds

[The fixture generator](cases.py) writes a shared data set in the
runner's temporary directory. The [C# source test](../../windows/tests/WhisperJot.Core.Tests/Settings/CsvVerificationTests.cs)
exports first. The [Swift tests](../../macos/JotCore/Tests/JotCoreTests/CsvVerificationTests.swift)
export their own files and import both sources. The C# importer reads
both files and reopens its store. Finally the independent Python CSV
parser checks the exported fields against the original data. Files cross
between the actual stores. No application windows or real user files are
needed.

- Each platform exports 820 entries. Each term encloses a sequence of
  zero to three symbols between `P` and `Z`. The alphabet contains a
  letter, comma, quote, tab, CR, LF, an accented letter, a CJK character
  and a joined emoji. The misheard field contains punctuation. The flags
  cycle through all 16 combinations of explicit casing, star, learned
  misspelling and user-chosen casing. All six columns and the stored order
  survive both local and cross-platform imports in this corpus.
- Both stores import 30 combinations of comma or tab, CR or LF or CRLF,
  and five encodings. These are UTF-8 with and without a byte order mark,
  marked UTF-16 in both byte orders and Windows-1252. The fixtures include
  quoted delimiters, doubled quotes and a quoted CRLF. Each imports four
  entries.
- A file with 2,003 unique new keys, case duplicates, an existing key and
  invalid rows imports 1,000, 1,000, 3 and then 0 entries. Each pass checks
  the stored terms, first corrections and remaining counts.
- [The portable Windows probe](../history/windows.py) checks the XAML
  bindings and compiles the import and export handlers from their first
  try blocks. [Picker and file substitutes](Feedback.cs) exercise success,
  cancellation, refused reads and writes, invalid input, paging, export
  contents and a failed Dictionary save. Rendering and actual OS picker
  behavior remain open. On the Mac the tests call the store directly and
  use the UTF-8 export encoding from [DictionaryView](../../macos/App/Sources/Windows/DictionaryView.swift).

[Fourteen Z3 checks](prove.py) cover atomic symbol quoting, progress
through the imports, explicit casing and spelling-rule eligibility.
The field induction starts after an opening quote. Each encoded symbol
keeps the record and cell parsers inside the field and emits one original
symbol. A closing quote before a separator or end closes both. This
argument applies to the [RFC 4180 quoting convention](https://www.rfc-editor.org/rfc/rfc4180.html#section-2)
with atomic separators. It excludes grapheme clusters that span a syntax
boundary, trimming and malformed input. Pagination assumes unchanged key
equivalence, no concurrent edits and a durable write between passes.
Four negative controls cover missing quote doubling, repeated overflow
keys, a blank casing flag and a changed ownership classification.

In a disposable copy, both exporters dropped the casing-choice flag for
starred rows and both import limits changed to 999. The native tests and
the independent parser detected the changed columns. The store and
Windows feedback tests also caught the smaller page size.

## Reproduction

Run `./scripts/verify.sh` from the root. To isolate the file tests with
the .NET 10 SDK on the path, run the commands below in order. The
counterexamples cause nonzero test exits. Keep both sets of files until
the independent comparison finishes.

```bash
export JOT_CSV_DIR="$(mktemp -d)"
python3 verification/portability/cases.py generate "$JOT_CSV_DIR"
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*DictionaryExportTests' --minimum-expected-tests 1)
JOT_VERIFY=1 ./macos/scripts/test.sh --filter CsvVerificationTests
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*CsvVerificationTests' --minimum-expected-tests 9)
python3 verification/portability/cases.py check "$JOT_CSV_DIR"
python3 verification/history/windows.py
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.portability.prove
```
