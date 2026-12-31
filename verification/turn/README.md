# Turns on an on-device model

A recording being decoded from History must not hold up a new dictation.
[LocalTurn](../../macos/JotCore/Sources/TranscriptionClient/Engines/LocalTurn.swift)
decides who uses the GGUF and TinyASR runtimes. The
[design](../../docs/design/macos-0.4/local-decoding.md#l2--a-background-retry-can-hold-up-a-new-dictation--high-when-it-occurs)
explains the failure it fixes.

Run the model from the repository root. It needs only Python.

```bash
python3 -m verification.turn.check
```

It explores every order of one saved recording and up to two dictations:
arrival, start, return, admission and decode deadlines, cancellation, a failed
or partial answer, deletion of the row and a switch of service. The largest
case has 45,744 states.
A request and its native call are separate, because a request can end first.

| Checked | |
| --- | --- |
| Always | At most one native call is inside. A dictation never waits for a saved run that has not been told to stop. Nobody waits for a free runtime. |
| Saved recording | It never starts ahead of a dictation, after its row is deleted or after its service is switched. Giving way is never a failure or an answer. A cancelled request is not restarted. |
| Admission | A saved waiter can expire independently of native return. It spends no attempt and releases only its own unused grant. |
| Dictation | It is sent once. |
| At the end | Every request has ended and the runtime is free. Without faults, every request has its words. A restart needs a new dictation, so there is no endless loop. |

Twelve controls each remove one rule and must fail for the expected reason.
Nine cover preemption and native ownership, including the runtime before
this change (`no turn`) and freeing the runtime when the request times out.
Three test admission by removing the wait bound, releasing another owner's
turn and charging a deferred attempt.

The model is written by hand from the Swift and is not extracted from it. The
[Swift tests](../../macos/JotCore/Tests/JotCoreTests/LocalTurnTests.swift)
replay the same cases against the real actor, both shipping engines and
[whole dictations](../../macos/JotCore/Tests/JotCoreTests/LocalTurnEndToEndTests.swift).
Finishing a decode assumes the native call eventually returns. For every
waiting state the model separately checks that the saved caller can time
out while that call is still running. The tests advance a controlled clock
to check the cumulative waiting budget and progress on other services.

The opt-in [SenseVoice](../../macos/JotCore/Tests/JotCoreTests/GGUFEngineTests.swift)
and [TinyASR](../../macos/JotCore/Tests/JotCoreTests/EndToEndDictationTests.swift)
probes use the same admission signal with real models. Each accepts the
long clip, admits the short dictation next and reads the long clip again
from the beginning. On 2026-12-31 both SenseVoice outputs matched their
uninterrupted references. TinyASR recovered all four expected phrases
from a ten-minute recording. The signal marks entry to the decode
closure. It cannot say which native instruction was executing.

The SenseVoice probe needs the pinned model and a short 16 kHz mono
speech CAF. It only reads them. For the other probe, follow the
[TinyASR instructions](../transcription/README.md).

```bash
JOT_GGUF_PROBE=1 JOT_GGUF_MODEL=sensevoice_small \
  JOT_SUPPORT_ROOT=/path/to/isolated-support JOT_LIVE_CLIP=/path/to/speech.caf \
  ./macos/scripts/test.sh --filter GGUFEngineProbeTests/testSenseVoiceRestarts
```
