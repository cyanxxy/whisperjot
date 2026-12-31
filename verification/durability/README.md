# Recording recovery at process exit

When a packet reaches a transcription sink, the master recording should
already contain it. [The reliability guide](../../docs/design/product-reliability.md)
also calls for playable audio after a process dies during recording.
The probes check these properties with synthetic samples and actual files.
They separate three questions.

| Question | Mac | Windows code on macOS |
| --- | --- | --- |
| Can a fresh process read all forwarded samples after abrupt exit? | Yes at 20 tested cuts | Yes at the same 20 cuts |
| Does normal shutdown preserve them? | Yes at four tested lengths | Yes at the same four lengths |
| Do batch encoders preserve those samples? | WAV and FLAC passed all 24 after the short-clip fix. | All 24 FLAC results decoded to the original samples. |

Eight short FLACs originally contained no frames, reproducing [an encoding finding](../encoding/README.md#short-mac-flacs-can-contain-no-audio).
The master recording remained readable in each case. The [Mac regression run](../README.md#macos-priority-fixes) covers the fix.

## Stopping an isolated recording

[The driver](processes.py) creates one private data root per recording.
The writer sends its own PID to the driver only after its sink receives
all the scripted audio. The driver checks that the PID matches the child
it launched and terminates that child with
[Python subprocess.kill](https://docs.python.org/3/library/subprocess.html#subprocess.Popen.kill)
on macOS. No recording application is selected by name or by an external
PID. The four control recordings instead go through the ordinary stop
path. The driver starts a fresh reader for each platform and runs recovery
twice per recording. The simulated transcription service must be called
exactly once.

The 20 cuts, in 16 kHz mono frames, are 1, 1,599, 1,600, 1,601, 3,200,
4,095, 4,096, 4,097, 4,608, 6,399, 6,400, 6,401, 8,000, 15,999,
16,000, 16,001, 32,767, 32,768, 32,769 and 64,000. The closed controls
use 6,400, 16,000, 32,769 and 64,000. Each packet has at most 1,600
samples. A cut is after the last scheduled packet, while the writer is
open. It does not interrupt the CPU within a file write.

### Mac

[CaptureExitWorker](../../macos/JotCore/Tests/JotCoreTests/CaptureExitWorker.swift)
links the Swift test bundle. It supplies a scripted capture graph to the
production [audio engine](../../macos/JotCore/Sources/AudioEngine/AudioCaptureEngine.swift)
and [coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift).
The live session records the exact bytes it receives. The driver stops
the child only after the worker confirms its session still says recording
and the sink bytes match the synthetic input.

On relaunch [RecoveryScanner](../../macos/JotCore/Sources/HistoryStore/RecoveryScanner.swift)
rebuilds the index. The scripted endpoint reads the CAF using the
[WAV encoder](../../macos/JotCore/Sources/TranscriptionClient/Meta/WAVEncoder.swift)
and returns a sentinel transcript. The test compares that payload with the
saved sink bytes. It also checks the [local reader](../../macos/JotCore/Sources/TranscriptionClient/GGUF/GGUFEngine.swift)
sample by sample and runs the [FLAC converter](../../macos/JotCore/Sources/TranscriptionClient/FLACEncoder.swift)
separately. The recovered status describes the WAV test path. A FLAC
request containing only a header cannot establish successful recognition.

A separate test reads the open CAF on the serial writer queue at each
of 41 callbacks, including a final one-frame packet. Every observed file
contained exactly the expected prefix. An early version of the probe
read only one buffer. It reported short reads on two longer recordings,
including the clean controls. Using the production loops to consume all
buffers resolved those observations. See the [AVAudioFile reference](https://developer.apple.com/documentation/avfaudio/avaudiofile).

### Windows

[The driver](Driver.cs) compiles the channel, metering, stop and write
loop from [WasapiCapture](../../windows/src/WhisperJot.Platform.Windows/WasapiCapture.cs)
using the [existing capture extraction](../capture/probe.py). It feeds
synthetic packets and uses the real [PcmFileWriter](../../windows/src/WhisperJot.Core/Audio/PcmFileWriter.cs).
The device thread and COM are absent. The driver seeds recording metadata
and provides a sink for observing the write boundary. This does not imply
that the Windows app currently streams microphone audio to a service.

[A new .NET worker](Worker.cs) runs the production [recovery scanner](../../windows/src/WhisperJot.Core/History/RecoveryScanner.cs)
and [FLAC encoder](../../windows/src/WhisperJot.Core/Transcription/FlacEncoder.cs).
The [independent decoder](../../windows/tests/WhisperJot.Core.Tests/Transcription/FlacEncoderTests.cs)
checks the encoded frames. The source generator, sink bytes, file bytes,
recovery input and decoded output agree at all 24 lengths.

## Conditional risk from partial writes

The Windows writer can continue after an I/O exception. If a failed
append commits some bytes, those bytes are absent from its frame count
and sink but remain in the file. The next successful append follows them.
An odd number of extra bytes changes which bytes form a sample.

1. Write a packet of 1,600 samples, then simulate an exception on the
   second packet after a selected prefix reaches the file.
2. Write a third packet successfully. The reported count and sink
   describe 3,200 frames. The gap marker is at 100 ms.
3. Read the resulting file through the batch encoder and decode it.
   With one extra byte the batch still has 3,200 frames, but the
   second half is byte-shifted. With two extra bytes it has 3,201 frames.

The tested prefixes in bytes are 0, 1, 2, 3, 511, 512, 1,599, 1,600,
1,601, 3,197, 3,198 and 3,199. The zero-byte refusal passed. The other
eleven changed the file and batch output. Seven left odd byte counts.
This is fault injection in a separate compiled copy of the writer.
The tests do not establish which prefix lengths a real Windows filesystem
can retain after a failing write. No disk was filled or faulted.

## Mac delivery and relaunch

The [delivery driver](delivery.py) extends the process checks from capture
through the point where History records an insertion outcome. It covers
[F14, F25 and F28](../../docs/design/product-reliability.md) for a single
interrupted session. Each of 14 exit points runs with complete or partial
words, Never or Forever retention, and the original or a different service
selected at relaunch. That gives 112 separate worker exits.

| Exit point | Expected on relaunch |
| --- | --- |
| The batch endpoint has decoded the recording but has yet to reply | Recover once with the original service. With a different service, keep the recording for manual Retry. |
| The transcript has reached the file, the index, or the inserter | Recover the stored words without a request, even when the index still says recorded or the audio has already gone. |
| The user corrects or deletes the row inside the insertion call | Keep the correction and original raw words, or leave both the folder and index empty after deletion. |
| Insertion returns one of four outcomes | Preserve the specific receipt for insertion, clipboard fallback, changed focus or secure input. |
| After a refused first write and successful edit, the process exits just before or after the insertion receipt | Keep the corrected words and their partial flag. A partial response still needs its recording even under Never. |
| The file stays read-only and no edit occurs. Exit during insertion or after its receipt. | Repair the matching file from SQLite. An unfinished insertion becomes a History recovery, and a completed insertion keeps its receipt. No new request is allowed. |

The [Swift worker](../../macos/JotCore/Tests/JotCoreTests/DeliveryExitWorker.swift)
uses the production coordinator, capture engine and SQLite store. It checks
one second of synthetic samples at the batch boundary. A scripted inserter
stands in for OS input. The driver checks the order of the app's History
callback against [DictationController](../../macos/App/Sources/DictationController.swift).
The worker supplies the retention setting explicitly. The fault cases make
only the temporary session folder read-only until insertion or relaunch. Run
as a regular user so the refusal takes effect.

A fresh reader checks the file, SQLite row and remaining audio before any
repair. It runs [recovery](../../macos/JotCore/Sources/HistoryStore/RecoveryScanner.swift)
twice, changing service between scans, then invokes the launch drain with
the original service online. Each step checks the expected texts, status,
partial marker, audio samples and cumulative request count. A request
interrupted before its answer was saved can be sent again. The request
count covers recovery only. No exactly-once network delivery is assumed.

### Partial transcript after a refused write

Before the fix, the first answer could reach only SQLite. A successful
History edit copied its raw text into the file and lost the partial marker.
With “Never keep audio” selected, the app then deleted the recording at
the insertion receipt or during recovery. The [correction path](../../macos/JotCore/Sources/HistoryStore/HistoryStore.swift)
now copies the marker with the raw words. A newer file transcript still
takes precedence over a stale row. Six [store cases](../../macos/JotCore/Tests/JotCoreTests/HistoryStoreTests.swift)
cross absent, complete and partial file transcripts with both index flags.
Removing the marker copy in a disposable build broke the store check and
both partial exit points under Never with the same provider. Their two
complete controls passed.

The [History protection tests](../../macos/JotCore/Tests/JotCoreTests/HistoryProtectionVerificationTests.swift)
also refuse the repair itself. SQLite must keep the original words,
the scanner must skip the request and a subsequent writable scan must
restore the partial marker and raw words. Separate fixtures exercise all
four completed receipts, a different UUID or folder and a newer schema.
They retain the only usable audio through refused or incomplete cleanup.
A [playable FLAC control](../../macos/JotCore/Tests/JotCoreTests/EncodingVerificationTests.swift)
decodes the orphaned upload sample by sample before recovery.

## Formal scope and controls

[Eleven Z3 checks](prove.py) cover the visible frame count at exit, byte
positions after a failed append, sample alignment, and progress on short
reads. Three negative controls require witnesses for buffered data lost
on exit, undetected alignment changes at equal frame counts and a read
loop skipping past the actual number of frames. The model uses mathematical
integers, fixed two-byte samples and immutable prefixes. It assumes
OS-visible data survives process termination. The checks do not prove
power-loss durability, behavior under device removal, recovery after
arbitrary crashes, real network delivery or recognition accuracy.

The [Mac delivery and cleanup obligations](prove.py) bring the module to
29 Z3 checks and 13 negative controls. An integer revision counts successful edits, including edits
that restore earlier wording. The induction step considers an accepted
or refused correction. A receipt rereads the latest committed revision.
The foreground model places an exit on either side of ordered file,
index, correction, receipt and purge steps. It allows both transcript
writes to fail. The recovery step assumes readable metadata, one previous
session, a successful recovery save and an intact recording whenever
words are missing. A separate branch allows refusal of the file repair.
The controls break flag selection, edit precedence, purge authorization,
the choice of file versus index, upload selection and removal accounting.

The Mac delivery checks assume atomic metadata replacement, a matching row identity,
serialized edits, a stable retention choice and successful eligible file
removal. They exclude interruptions inside SQLite or filesystem operations,
parallel writers,
AppKit termination timing and real paste or Return delivery.

In a disposable copy, forwarding the Mac packet before writing it broke
all 41 open-file comparisons. The process-exit check alone still passed
for the master files because the delayed write could finish before the
child was stopped. Buffering Windows PCM in a 128 KiB stream buffer lost
the recording at all 20 forced exits while all four normal stops passed.
These changes were confined to the scratch tree.

## Reproduction

Run `./scripts/verify.sh`, or run each of the following from the root on
an Apple silicon Mac. Build the test bundle before launching the workers.
Keep Swift test processes serial. The Windows process check still reports
the injected partial writes.

```bash
swift build --build-tests --package-path macos/JotCore
python3 -m verification.durability.processes mac
python3 -m verification.durability.delivery
python3 -m verification.durability.processes windows
JOT_VERIFY=1 ./macos/scripts/test.sh --filter DurabilityVerificationTests
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.durability.prove
```
