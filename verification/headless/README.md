# Windows headless dictation

The [command](../../windows/src/WhisperJot.Headless/Program.cs) checks the
selected service before starting. A quit during startup must close
admission and save an active recording before disposal.

## A saved key for a different service

The original command could start with a key for another service. The
[reference cases](check.py) now supply 176 expected outcomes to the
[entry-point tests](HeadlessTests.cs). The tests run the command and
the production readiness check against each configuration, using
simulated credentials and local files. They compare startup, the chosen
service, the destination of any request and the command exit code.

The inputs include all nine providers, normal and verbose startup, the
presence of Gemini and OpenAI keys, and each other selected service's
own key. Microsoft also needs a valid resource name. Local providers
need both a runtime and an installed model.

Two further cases give the command an available Gemini key and unusable
settings. Both must fail before capture or dispatch and release the lock.
In a disposable copy, allowing a Gemini key to authorize another selected
service produced 54 mismatches in the 176 cases.

## Ctrl+C while recovery is running

### Acceptance and deterministic replay

On 2026-12-31 the portable check sometimes read the cancellation
token before the command's posted Ctrl+C handler ran. Awaiting a worker
that has already finished can continue synchronously. Posting the signal
and handling it are separate events.

Run all twelve startup orders, a late timeout, a repeated quit during
the launch drain and the held and locked recording controls in two
modes. One dispatches startup interrupts from a pool worker. The other
delivers the simulated signal inline, so the owner has not pumped the
posted handler when the signal returns. In both modes require one
unconditional turn of the production FIFO dispatcher after delivery
before inspecting the linked token, queue stop and service lifetime.
Do not wait for a particular flag to become true. A missing handler
must still fail. Keep the existing PCM, terminal status, request,
insertion and folder ownership checks. Removing the owner turn must
fail the inline control without timing assumptions. This change only
affects the verification fixture.

The [fixture](Fixtures.cs) checks the owner context on both sides of
the yield. All 18 cases passed on the portable runner. Removing just
the yield in a disposable copy failed all four inline controls. The
other 14 cases passed in that run.

### Original failure

[WhisperJotServices.StartAsync](../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
arms the hotkey before awaiting recovery and queue startup. Originally
Ctrl+C marked the quit task complete, but the command awaited startup
before it awaited that task. Service disposal calls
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
`./scripts/verify.sh`. The finite model keeps the original violations as
negative controls. The native replay checks the current implementation.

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
The probe extracts the service factory, readiness and model-choice methods, keeps the
order of the four startup awaits, and keeps the coordinator and folder
steps of disposal. It substitutes controlled tasks for the actual hook,
workstation, recovery and retry operations. The settings file, folder
lock, coordinator, session metadata, model picker and routing decisions
are real. Test files live in temporary directories. The probe never
runs native inference, downloads a model, talks to a real endpoint or
posts input to another app. Real Windows console delivery, native hooks,
platform resource disposal and Native AOT execution remain unchecked.
