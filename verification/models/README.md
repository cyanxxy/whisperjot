# Local model files and selection

The Mac app offers a [fixed catalog](../../macos/App/Sources/Windows/SettingsWindow.swift).
Windows also lets users pick a GGUF file and copies it into the app's
models directory. A successful import should offer the selected bytes,
preserve the source and keep the picker consistent with the saved model.
A failed attempt should leave an earlier installation usable.

## Windows offers copies with an incomplete header

The [synthetic files](cases.py) declare a single tensor. Stop copying at
each of 46 positions from the end of metadata through the byte immediately
before the end of the tensor descriptor. Repeat for GGUF versions 2 and 3.

The [Swift reader](../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFHeader.swift)
rejected all 92 incomplete headers. The [C# reader](../../windows/src/WhisperJot.Core/Transcription/Gguf/GgufHeader.cs)
reads the tensor count, then stops at the end of the metadata. The
[Windows importer](../../windows/src/WhisperJot.Core/Transcription/Gguf/ImportedModels.cs)
accepted all 92 copies. A fresh list returned each model and the installed
check passed. This establishes that an interrupted file can reach the
picker. The tests never ask a native runtime to load it.

## Re-import can retain the wrong bytes

1. Import a synthetic version 3 file. Restore a different, equal-length
   version 2 file in place of the app's copy, leaving the source alone.
2. Select the original version 3 file again. Import returns success and the
   same model ID. The app's copy still contains version 2.
3. Repeat with a one-byte-short local file. The importer replaces it with
   the complete version 3 file.

The importer checks the existing destination's length before moving the
new temporary copy. It can therefore discard the replacement even when
the two files differ. The test compares the actual bytes and verifies the
source is still intact. It does not depend on a model failing to load.

## A refused manifest can leave an invisible model

The importer moves the completed file before writing its JSON manifest.
Create a directory at the manifest location in a fresh test installation.
The write fails, the importer reports an error, and the temporary copy is
gone. The final file still occupies 2,098,112 bytes. It has no list entry
from which the user can remove it. Removing the obstruction and importing
again makes the file visible. The same source survived both attempts.

## The open picker can keep the earlier name

Import a file without a declared name as `Alpha.gguf`, then import the
same bytes as `Beta.gguf`. There is one saved identity. The success card
says Beta, while the existing row and its accessible remove label still
say Alpha. A new window shows Beta.

[TranscriptionPage.RowOf](../../windows/src/WhisperJot.App/Pages/TranscriptionPage.Local.cs)
caches each [LocalModelRow](../../windows/src/WhisperJot.App/Pages/LocalModelRow.cs)
by model ID. The name is assigned when that row is constructed. The
[service](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
refreshes the imported model list when an import succeeds. Reusing the
old row keeps its original name even though the refreshed manifest and
selection refer to the current import.

## Removal and re-import can leave an unmatched file

Start with an installed copy. Overlap removal with a second import of
the same bytes. In the [model](cases.py), C checks whether the existing
copy has the expected size, P conditionally places the new file and M
writes its manifest. X deletes the old file and Y deletes its manifest.
The ten orders preserve CPM and XY internally. The [C# probe](windows.py)
inserts [scheduling points](Steps.cs) around the production import steps
and runs the two actual removal statements in those gaps.

| Orders | State after both operations |
| --- | --- |
| XYCPM, XCYPM, XCPYM | File and manifest present |
| CXPMY, CPXMY, CPMXY | Both absent |
| XCPMY | File without a manifest |
| CXYPM, CXPYM, CPXYM | Manifest without a file |

All ten results agreed with the model. In four orders, the resulting
directory differs from both serial outcomes. For example, XCPMY removes
the old file, installs the new copy and its manifest, then deletes the
new manifest. This is a component-level interleaving. The probe does not
measure how often two user actions overlap on Windows.

## Conditional risk during an interrupted manifest rewrite

[File.WriteAllTextAsync](https://learn.microsoft.com/en-us/dotnet/api/system.io.file.writealltextasync?view=net-10.0)
truncates an existing file before rewriting it. The [test adapter](Picker.cs)
injects an I/O failure immediately after truncation, midway through the
new text or immediately before its final brace. After a repeat import the
existing model disappeared from a fresh scan in all three cases. Its data
file remained and another successful import restored it. This models
specific persisted prefixes. It does not establish how a real disk or
power interruption will leave the file.

## What was checked

The [pinned ggml header](https://github.com/handy-computer/transcribe.cpp/blob/af4ea6d44ebf23ab6b70b6d698b8bb50d2ec3982/ggml/include/gguf.h)
and [.NET file move contract](https://learn.microsoft.com/en-us/dotnet/api/system.io.file.move?view=net-10.0)
were reviewed on 2026-12-26. The files are generated locally, with a
single aligned F32 payload and synthetic metadata. They are format
fixtures and contain no speech model weights suitable for recognition.

- Both readers receive 42 headers covering two versions, seven families
  and three metadata variants, including empty tokens and arrays, numeric
  skips, multilingual names and a long name containing joined emoji.
  The [Swift checks](../../macos/JotCore/Tests/JotCoreTests/ModelFileVerificationTests.swift)
  also validate every file against matching and mismatched catalog entries.
  They cover 63 settings transitions across seven choices and two missing
  choices, plus partial files and three final lengths per catalog entry.
- The [Windows checks](../../windows/tests/WhisperJot.Core.Tests/Transcription/ModelFileVerificationTests.cs)
  import and re-import 36 files, then resolve each ID from a fresh list.
  The six Granite cases exercise the current import exclusion. Built-in
  availability and import eligibility are separate decisions. The tests
  check that removing a chosen import selects no substitute and that two
  different files with one display name remain independent.
- Four cancellations cover the start and each of three progress reports.
  A fifth attempt completes. Each uses the production copy loop and checks
  the original, temporary files and visible entries. Cancellation after
  the copy loop and before publication remains open.
- [Seventeen Z3 checks](prove.py) cover copy progress and offsets,
  header arithmetic, alignment, publication, selection by ID and display
  name length. Six controls check short reads, missing descriptors,
  same-length copies, failed publication, truncated replacement metadata
  and an outdated label. The models assume a fixed source, whole writes,
  distinct opaque IDs, valid dimensions and mathematical integer counts.
- The portable UI probe compiles the original import handler after picker
  creation, the service's import and cache logic, the row lookup and the
  row itself. It substitutes the picker, controls and arrival notification.
  The production list is reread explicitly after each import. Actual WinUI
  dispatch, device lifetime, OS file sharing and inference are outside the
  checks.

In a disposable copy, accepting any declared architecture caused all 42
Mac mismatch checks to fail. On Windows, ignoring cancellation copied all
three chunks after a pre-cancelled request. Falling back to a built-in
model after removing the selected import failed both selection checks.
These deliberate changes are separate from the findings above.

## Reproduction

Run `./scripts/verify.sh`, or run each focused command below from the root
with the .NET 10 SDK on the path. The Windows checks currently reproduce
the issues above.

```bash
export JOT_MODEL_CASES="$(mktemp -d)"
python3 verification/models/cases.py "$JOT_MODEL_CASES"
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.models.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter 'ModelFileVerificationTests|GGUFHeaderTests'
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests --explicit on \
  --filter-class '*ModelFileVerificationTests' '*ImportedModelsTests' --minimum-expected-tests 7)
python3 verification/models/windows.py "$JOT_MODEL_CASES"
```
