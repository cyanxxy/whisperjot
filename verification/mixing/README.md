# Microphone samples and packet boundaries

The Mac can discard a 400 ms recording because some of its samples remain
in the converter at stop. Windows counts midstream discontinuities without
passing a warning to the coordinator. A separate Mac component check found
that repeated floating-point silence can trigger a restart.

## Duration at stop

[AudioCaptureEngine](../../macos/JotCore/Sources/AudioEngine/AudioCaptureEngine.swift)
feeds each tap buffer to `convertBuffer` once. The input callback answers
`.noDataNow` on a second request. Stop waits for the tap and writer, but
never signals end of stream to the converter. The
[coordinator](../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
compares the written duration against `minimumSendableDuration` of 0.4 s.

[MixingVerificationTests](../../macos/JotCore/Tests/JotCoreTests/MixingVerificationTests.swift)
feeds a 437 Hz tone to the production converter with the same output
capacity as `ingest`. After the final call, the test asks that converter
for its remaining samples using `.endOfStream`. Across nine rates, two
lengths (400 ms and one second) and four packet patterns, 65 of 72
conversions left at least one sample with absolute Int16 amplitude above
500. Including the tail, all 72 durations were within one frame of the
reference and all upward zero-crossing counts were within two cycles.
The patterns are 100 ms, 1,024 frames, a repeating sequence of 113, 512,
2,047 and 37 frames, and the complete clip in one buffer.

Packet size matters even at 16 kHz. A 400 ms clip submitted in a single
buffer returned 4,096 frames immediately and 2,304 more on drain. The
same samples in four 100 ms buffers returned all 6,400 immediately.
Four separate processes reproduced the same counts and tail peaks for
all 72 conversions. Only the four-packet case was tested through History.

A second test drives a scripted microphone, real capture, stop, coordinator,
History and a stub recognizer. These are the 400 ms results for four
100 ms packets. The tail column comes from the direct converter replay.

| Input Hz | Frames written | Extra frames on drain | Recognizer calls | History rows after reindex |
| ---: | ---: | ---: | ---: | ---: |
| 8,000 | 6,368 | 32 | 0 | 0 |
| 16,000 | 6,400 | 0 | 1 | 1 |
| 22,050 | 6,388 | 12 | 0 | 0 |
| 24,000 | 6,389 | 11 | 0 | 0 |
| 32,000 | 6,392 | 8 | 0 | 0 |
| 44,100 | 6,294 | 106 | 0 | 0 |
| 48,000 | 6,352 | 48 | 0 | 0 |
| 88,200 | 6,297 | 103 | 0 | 0 |
| 96,000 | 6,354 | 46 | 0 | 0 |

All eight short outputs ended as silent with the CAF removed. The 16 kHz
control inserted text. The one-second 48 kHz converter replay left 262
frames, or about 16 ms. These are measurements of synthetic signals on
this Mac. They establish a duration error and loss of the complete short
recording. They do not measure intelligibility or the incidence of lost
words in real dictations. Apple's [converter priming](https://developer.apple.com/documentation/avfaudio/avaudioconverterprimeinfo)
and [end-of-stream status](https://developer.apple.com/documentation/avfaudio/avaudioconverterinputstatus/endofstream)
describe the API boundary. The exact counts may vary with the OS.

## Channels and repeated silence

The [mixer](../../macos/JotCore/Sources/AudioEngine/ChannelMixer.swift)
keeps channels within 20 dB of the loudest and falls back to the first
loudest channel if cancellation cuts RMS below half its level. A scalar
Double oracle uses sums of squares and compares both output samples and
meter values to within 0.000002. It covers every assignment of five
alternating amplitudes (0, 1,024, 8,192, 16,384 and −16,384) to two,
three or four lanes. Another 17 cases put a single signal in each
position of two, three, four or eight lanes. All 792 layouts passed for
Int16, Int32 and Float32, each in both interleaved and planar
[PCM buffers](https://developer.apple.com/documentation/avfaudio/avaudiopcmbuffer).
The Int32 and Float32 values are scaled from the same Int16 signals.

The [stuck-input detector](../../macos/JotCore/Sources/AudioEngine/CaptureLifecycle.swift)
passed all 4,374 seven-buffer sequences over silence and two distinct
Int16 signals in lane two, across both layouts. It exempts silence by
checking for nonzero bytes. In a separate Float32 replay, changing one
sample from +0 to −0 left the meter at zero. Seven identical buffers
then triggered two restart decisions and a give-up decision in each
layout. With +0 all seven remained fresh. This reproduces a component
contract violation. Whether a physical microphone repeatedly delivers
that representation remains unknown.

## Windows packet flags

The [portable probe](../capture/probe.py) extracts the format request and
managed loop from [WasapiCapture](../../windows/src/WhisperJot.Platform.Windows/WasapiCapture.cs).
[Packets.cs](Packets.cs) supplies the event wait, device, memory lease and
flag values in place of COM. The production request specifies shared-mode
conversion to mono 16 kHz PCM, 16 bits, two bytes per frame. The test
overwrites the leased array immediately on release and fills even silent
packets with nonzero samples. It schedules a final drain before starting
the writer. The actual channel, file writer and stop summary run on .NET.

All 256 combinations of silence and discontinuity flags on the first
four packets passed PCM, frame count and discontinuity count comparisons.
Packet lengths are 1, 1,599, 1,600, 3,200 and 3,200 frames, with the last
packet always ordinary. The first flag may mark stream startup. See
Microsoft's [buffer flags](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/ne-audioclient-_audclnt_bufferflags)
and [GetBuffer](https://learn.microsoft.com/en-us/windows/win32/api/audioclient/nf-audioclient-iaudiocaptureclient-getbuffer).

For each of 16 discontinuity subsets with no silent packets the real
coordinator completes insertion. A flag after the opening packet increments
`_discontinuities` but leaves `_gapMarkers` unchanged. All 14 cases with
a later flag omitted both the positive marker and the missing-words
warning. The two controls passed. The expected markers use the number
of preceding frames divided by 16,000. They locate the discontinuity
without guessing how long the device stopped. The warning expectation
applies [F26](../../docs/design/product-reliability.md) to a reported
midstream dropout. A driver flag alone cannot establish that spoken words
were lost.

## Formal scope and controls

[Z3](prove.py) checks 21 properties of the reference arithmetic and
transition rules. These include lane indexing, the equivalence of power
and RMS thresholds, normalized mixing, restart limits, a rational sample
clock, admission at 6,400 frames and dropout accounting. Carrying the
division remainder preserves the duration equation across any number
of packets. A positive deficit at exactly 400 ms necessarily fails
admission. Six negative controls cover unit stride, phase cancellation,
signed zero, truncation per packet, withholding 48 frames and logging a
dropout without a marker.

The proofs use mathematical integers and reals plus the 32-bit encoding
of zero. They assume positive rates and packet lengths, finite normalized
samples and no counter overflow. Native comparisons are bounded. The
proofs do not certify Accelerate rounding, the converter implementation,
arbitrary audio, hardware delivery, Windows format conversion, live COM
timing, real restarts or competing stop callbacks.

In a disposable copy, lowering the mixer threshold from 0.1 to 0.01
caused 852 sample comparisons to fail. The first pair was a 16,384
lane beside a 1,024 lane. Changing the Windows block alignment from
two bytes to four broke the format assertion. Writing ones into silent
packets broke the independent PCM comparison at the first sample.

## Reproduction

Run `./scripts/verify.sh` or these commands from the repository root.
The arithmetic checks pass. Both native probes reproduce open findings.
The Windows command includes the [earlier capture cases](../capture/README.md).

```bash
uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 \
  python -m verification.mixing.prove
JOT_VERIFY=1 ./macos/scripts/test.sh --filter MixingVerificationTests
python3 verification/capture/probe.py
```
