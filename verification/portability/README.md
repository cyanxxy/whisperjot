# Dictionary file portability

A Dictionary backup should preserve what the app types. An import that
reports success should still be there when the user reopens the app.
The transfer tests cover three former sources of data loss. The Windows
write-failure case below remains open.

## Learned corrections and casing

Both exporters append `term_learned` to the six existing columns. The
`learned` flag still describes the wrong form, which can be a guess on
a user-owned term. An older file without term ownership imports as CSV
entries. The original owner cannot be inferred from those files.

Learn `Apollo` with `Atlas` as its wrong form, learn `Atlas` separately,
then star `Apollo`. Both replacement engines should correct `Atlas` to
`Apollo` before and after restore. Giving the second term CSV ownership
would protect it from that correction.

Exports write the effective casing even when an older entry has no
stored setting. This keeps `silver birch` lowercase for a legacy
`Silver Birch` entry. Blank cells in older or hand-written files still
request the current default.

## Unicode spelling aliases

Six- and seven-column Dictionary backups compare the encoded sequences
of both lowercase and uppercase spellings. This keeps the Windows pair `Ångstrom` and
`A` followed by U+030A and `ngstrom` separate on Mac. It also keeps the
Mac pair `σ` and `ς` separate on Windows. The tests check both terms and
their separate corrections, `First` and `Second`. Ordinary imports still
use the destination's native comparison. Both editors allow a change to
either alias’s correction while preserving its exact term. Renaming an
entry onto a term that already exists still fails.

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
  misspelling and user-chosen casing. Rows with learned misspellings include both
  learned and user-owned terms. The checks cover all seven columns and
  stored order in local and cross-platform imports.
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
the .NET 10 SDK on the path, run the commands below in order. The Windows
write-failure case still causes a nonzero test exit. Keep both sets of files until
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
