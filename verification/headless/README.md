# Windows headless dictation

The [command](../../windows/src/WhisperJot.Headless/Program.cs) can start
without a usable selected service. It can also keep accepting hotkey input
after Ctrl+C while startup recovery is pending. These findings concern
the command-line host. The WinUI app has a different entry point.

## A saved key for a different service

Select Gemini and provide only an OpenAI key in the test fixture. Run the
default command. The readiness check for Gemini returns false, but the
separate OpenAI presence check lets startup continue. The command displays
dictation instructions. The real [router](../../windows/src/WhisperJot.Core/Transcription/RoutingTranscriptionService.cs)
still picks Gemini. In the probe, its scripted endpoint reports that the
selected service is unavailable. The row fails, no words are inserted and
the command returns zero on a later normal quit.

This is a mismatch between the startup check and the configured destination.
The tests observed no switch to a different provider. A local provider
without an installed runtime has no registered endpoint. In that case the
router rejects the request before calling an engine.

The [model](check.py) and [entry-point tests](HeadlessTests.cs) cover all
nine Windows providers, normal and verbose startup, both key-presence
checks in the command and the remaining inputs to the selected service's
readiness check. The two special providers reuse their own presence bit.
Local models have separate runtime and installation bits.

| Selected service | Configurations | Started despite being unavailable |
| --- | ---: | ---: |
| Gemini and OpenAI | 16 | 4 |
| Other five cloud providers | 80 | 30 |
| Parakeet and GGUF | 64 | 36 |
| Total | 160 | 70 |

All 64 ready configurations started. The command refused 26 unready
configurations. These are counts of distinct inputs, not estimates of
real-world frequency. Presence is a Boolean fixture. No key is read from
Credential Manager or sent to a service.

## Ctrl+C while recovery is running

[WhisperJotServices.StartAsync](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
arms the hotkey before awaiting recovery and queue startup. Ctrl+C marks
the quit task complete, but the command awaits startup before it awaits
that task. Only service disposal calls
[BeginTermination](../../windows/src/WhisperJot.Core/Session/DictationCoordinator.cs),
which closes admission and prevents a newly finalized recording from
starting transcription.

For example, begin recording while startup recovery is pending, press
Ctrl+C, then release the dictation key before recovery finishes. The
coordinator still accepts the release. The simulated service replies
immediately, the insertion spy receives the text and History metadata
ends as inserted. The intended quit path saves the recording for the
next launch without sending it for transcription.

The check interleaves four events. H presses the key and finishes opening
the microphone, U releases it, Q delivers Ctrl+C, and S completes startup.
H must precede U. Of the 12 resulting orders, three violated that quit
behavior in both the model and the C# replay.

| Order | Expected | Observed |
| --- | --- | --- |
| HQUS | Save the active recording for the next launch | One request and one insertion |
| QHUS | Remain idle after quit | A new recording, one request and one insertion |
| QHSU | Remain idle after quit | A new recording saved for the next launch |

All other orders matched. Separate controls verified that a held or
locked recording was stopped once, its synthetic PCM stayed intact and
it was marked recorded when no release intervened. When startup and quit
have both occurred, the schedule gives disposal priority over further
input. It excludes other races between a pending quit continuation and
already queued hotkeys. Actual service response time determines whether
an attempted transcription can finish before disposal.

## Dispatch and command coverage

The [owner dispatcher](../../windows/src/WhisperJot.Platform.Windows/SerialSynchronizationContext.cs)
serializes work on the calling thread. The finite model has two producers
with two operations each, all 16 assignments of asynchronous Post and
blocking Send, and closure at any step. Across 3,208 states, 4,672 edges
and 480 terminal states, accepted work drains in order exactly once.
Removing the drain or reversing dispatch order produces a counterexample.
The model assumes atomic queue operations, callbacks that return and
a main task that completes. It makes no scheduling fairness claim.

The C# test replays the six order-preserving interleavings of two pairs
of messages for all 16 operation assignments. A worker serializes those
96 input sequences. It checks thread identity, inline owner Send, drain
at completion, a late Post, restoration of the previous context and
propagation of a sent callback's exception. It does not force concurrent
OS thread schedules.

Additional checks cover the following cases.

- 382 invalid argument lists of lengths one to three over seven tokens.
  They exit with usage status before service creation.
- Twelve setup cases with synthetic input, a simulated console and a
  memory-only save spy. No real store is opened.
- A competing data-folder lock, refusal before capture and successful
  reopening after release, in a single process on macOS.
- Listing, an unknown model, the Parakeet shorthand, every built-in model
  with no runtime, already installed, successful download or refused
  download, and an imported fixture with and without the runtime.
- The [Core selection test](../../windows/tests/WhisperJot.Core.Tests/Transcription/LocalSelectionVerificationTests.cs)
  checks all 7,774 ordered selections across 46 languages and 13 models
  including the synthetic import. It checks the picker, saved provider,
  preservation of the other local service's choice, reload decision and
  removal of an imported model.

## Reproduction and limits

Run the following commands separately from the repository root or use
`./scripts/verify.sh`. Both headless commands currently exit unsuccessfully
on the findings above. The separate selection test should pass.

```bash
python3 verification/headless/check.py
python3 verification/headless/probe.py
(cd windows && dotnet test --project tests/WhisperJot.Core.Tests \
  --filter-class '*LocalSelectionVerificationTests' --minimum-expected-tests 1)
```

[probe.py](probe.py) creates a disposable .NET 10 test project on macOS.
It wraps the command's top-level statements in a method, resets the last
status line between invocations and redirects console I/O in both
the command and [logger](../../windows/src/WhisperJot.Headless/StderrLogger.cs).
It compiles the production owner dispatcher, links Core and uses the
repository's existing test dispatcher fixtures for capture and insertion.

[Fixtures.cs](Fixtures.cs) supplies the Windows-facing service boundary.
The probe extracts the readiness and model-choice methods, keeps the
order of the four startup awaits, and keeps the coordinator and folder
steps of disposal. It substitutes controlled tasks for the actual hook,
workstation, recovery and retry operations. The settings file, folder
lock, coordinator, session metadata, model picker and routing decisions
are real. Test files live in temporary directories. The probe never
runs native inference, downloads a model, talks to a real endpoint or
posts input to another app. Real Windows console delivery, native hooks,
platform resource disposal and Native AOT execution remain unchecked.
