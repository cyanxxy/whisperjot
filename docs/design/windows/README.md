# Windows reliability and Mac parity

Baseline `f49b2d4a978e01ab42087cc1b7a79eadd2795df9`, 2026-12-30.
The comparison starts at the shared reliability changes in `aae0f2b` and
includes earlier open counterexamples in [verification](../../../verification/README.md).
The Swift implementation defines shared behavior. The Windows application
retains its own shortcuts, foreground insertion rules, PCM master, optional
tone pass and GGUF runtime.

## Review record

The initial regular Windows run passed 1,237 cases and skipped 117 opt-in
cases. The broader baseline reproduced 49 failures in the Windows Core
suite and 33 in portable platform and UI probes. Several cases exercise the
same underlying defect. These counts describe the starting point.

| Area | Finding and change | Regression coverage |
| --- | --- | --- |
| Recording and delivery | A late password verdict could follow an upload. Gate dispatch, offline parking and automatic recovery on the verdict. Cancel pending microphone and keyboard work on lock or quit. | [Destination](../../../windows/tests/WhisperJot.Core.Tests/Session/DestinationTests.cs), [capture](../../../verification/capture/README.md), [workstation](../../../verification/sleep/README.md) |
| Cloud services | A setting change could separate the selected model from the encoded audio. Bind a request once, reject redirects, classify refusals before retry and preserve partial audio. | [Provider contracts](../../../verification/transcription/README.md), [OpenRouter policy](../../../windows/tests/WhisperJot.Core.Tests/Transcription/OpenRouterPolicyTests.cs) |
| History | A failed one-time retry could authorize automatic work. An older response could overwrite a later correction. Bind the destination, preserve manual-only decisions and compare correction identities. | [Recovery and retry](../../../windows/tests/WhisperJot.Core.Tests/History/TranscriptionTargetTests.cs), [editing](../../../verification/deletion/README.md) |
| Settings and keys | A stale notification could change retention. A successful key check could undo a later removal. Read current settings on the owner thread and invalidate outstanding checks when removal begins. | [Settings](../../../verification/preferences/README.md), [key checks](../../../verification/ownership/Setup.cs) |
| Text and learning | Cleanup could change a number or a negation. Combined Undo could remove a manual edit. Compare quantities and clauses, and track ownership of each learned change. | [Text](../../../verification/text/README.md), [learning](../../../windows/tests/WhisperJot.Core.Tests/Learning/LearningVerificationTests.cs) |
| Models and distribution | A short replacement download could repeat indefinitely. A failed manifest update could hide a model. Bound retries, protect publication and check the installed protocol handler. | [Downloads](../../../verification/downloads/README.md), [imports](../../../verification/models/README.md), [release checks](../../../verification/release/check.py) |

For 0.3.5 the Mac verification run passed 993 cases, including the
regenerated proof fixtures and shared vectors. The Windows replay exposed
a stale test that edited a recording before its transcript existed. The
revised test rejects that stale snapshot, confirms the current row and
checks the saved correction after reindexing. All 1,454 Windows cases
passed on replay. The portable checks use simulated platform boundaries.
Native Windows packaging and installation run in the release workflow.

Review also covered three regressions. An unreadable older recording must
remain manual across relaunches. A failed or partial retry must preserve
a complete transcript whose only copy is in SQLite. Invalid settings must
stop startup without overwriting the file, and a failed service selection
must leave the next dictation key press usable.

## Acceptance criteria

For each case, drive the production code with a temporary data root,
scripted endpoints and a virtual clock. Check the visible outcome and reload
the files. Include a successful control beside each rejection. No probe
needs access to a user's microphone, key store, clipboard or account.

### 1. Capture and delivery

* **Privacy before upload.** Release while the key-down UI Automation
  password check is pending. A positive verdict must discard the session
  with zero transcription calls, even if the recognizer would complete
  immediately. A negative verdict releases the request exactly once.
  Preserve the existing bounded platform timeout and inaccessible-field
  policy. A stale answer may never cancel a newer session.
* **Lock and keys.** Exercise a missed release before and after the
  workstation callback, including unlock before completion. No typing or
  submission may follow that interruption. Invalidate expired or disabled
  double taps and binding changes even if the timer is late. Repeats and
  hook resynchronization must neither create a new gesture nor leak a
  swallowed key. Keep the original clipboard snapshot across a busy restore
  followed by a second paste. Stop when ownership or focus changes.
* **Microphone.** A terminal notification during startup must terminate
  the session. A late open cannot revive a stopped device. Preserve every
  complete PCM frame, report a dropped tail and any opening or midstream
  loss, and place a restart marker after the preceding queued frames.
  Check WASAPI's initial discontinuity separately from a later dropout.
* **Shutdown.** Quit closes admission before concurrent hotkey and
  recovery work. Preserve held audio without a new upload or insertion.

### 2. Destination and provider contracts

* **Select once.** Capture settings at key-down and at an explicit Retry.
  Use the same provider, model, endpoint or Azure resource, language,
  formatting mode and local identity through encoding, hint fallback,
  second chances and History. Read keys at dispatch. Stop a stale
  authorization before another send. A disabled or unavailable optional
  tone pass preserves the successful transcription with local replacements.
  Persist only stable identifiers and an opaque destination fingerprint.
* **Bind automatic work.** A queued or interrupted recording waits when
  its authorized destination changes. Restoring that selection permits
  eligible work again. Keep provider-only legacy rows compatible and
  unknown services blocked. A failed manual switch cannot grant a new
  automatic authorization. A successful retry records the actual target.
  Test a fresh process, provider/model changes during encoding, deletion,
  and a credential change before the next request.
* **Requests.** Implement the applicable buffered Windows cases in
  [G1–G12](../transcription/google.md) and [O1–O8](../transcription/openrouter.md).
  Validate keys and model choices, reject malformed or mixed error/success
  replies, retain partial words and audio, bound the serialized body, and
  preserve completion tokens. Count actual sends. Media refusal, daily
  quota, caller cancellation and an expired deadline prohibit a resend.
  Only retry changed hints. Honor server waits across relaunch. Check
  just before, at and after deadlines. Logs and diagnostics must exclude
  keys, server echoes and dictated terms.
* **Tone.** Reject incomplete, thought-only and meaning-changing rewrites,
  including changed amounts and repeated negations. Preserve the raw answer
  and Dictionary replacements on a failed cleanup. Only credit an applied
  cleanup model. Test the final insertion and reloaded History together.

### 3. History, settings and feedback

* **Durability.** Check edits and deletions between request, completion
  and publication, including a correction back to the original words.
  A stale Retry must neither resurrect a row nor overwrite a saved edit.
  Preserve retryable audio on failed persistence. Require a nonempty file
  for Retry. Resolve visible actions against the current row and destination.
  A search started under an older query must never replace a newer result.
* **Preferences.** Apply Advanced once, with read-back and accurate
  feedback on refusal. A delayed notification or retention sweep must
  respect newer settings. Read controls before deferring edits. Preserve
  intent when an unavailable document becomes readable. Never confirm
  deletion of learning evidence or Dictionary import before it persists.
* **Feedback.** Keep missing-word warnings ahead of competing background
  notices. Show slow processing and elapsed time with animation disabled.
  Check early and redirected launches, key checks, readiness and Ctrl+C
  during startup with the portable adapters.

### 4. Local models and language

* **Files and runtime.** Non-advancing downloads must terminate within
  their retry budget. Validate complete GGUF headers and descriptors before
  publication. Preserve a working import across cancellation and manifest
  failures, repair a corrupt same-size copy and order removal against
  re-import. Idle unloading must survive a busy speech detector.
* **Dictionary.** Keep identity stable on deferred writes, canonicalize
  equivalent spellings for evidence and refusals, count an observation
  once, and preserve explicit removals beyond pending evidence eviction.
  Replay the Mac CSV fixtures in both directions. Protect later manual
  edits from Undo.

## Platform boundary and evidence

The Mac release packaging, Apple permissions, AppKit, Core ML and live
streaming implementations have no direct Windows equivalent in this
build. The separate [TinyASR plan](../transcription/telegram.md) requires
native decoder verification on Windows before enabling packs. No new
provider or network host is implied by these reliability fixes.

Check the [MAI reference](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe)
and [transcription REST contract](https://learn.microsoft.com/en-us/rest/api/speechtotext/transcriptions/transcribe?view=rest-speechtotext-2025-10-15)
against the captured multipart request and shared vectors. Keep
[Windows 10 1809 compatibility](https://learn.microsoft.com/en-us/windows/apps/get-started/versioning-overview)
and [source-generated serialization](https://learn.microsoft.com/en-us/dotnet/standard/serialization/system-text-json/source-generation).
Use [FakeTimeProvider](https://learn.microsoft.com/en-us/dotnet/core/extensions/timeprovider-testing)
for time-dependent checks. Microsoft documentation reviewed 2026-12-30.

Run `./scripts/test.sh`, `./scripts/build.sh windows`, `./scripts/build.sh macos`
and `./scripts/verify.sh` sequentially. The last includes explicit fault cases
and generated traces. Keep the properties and negative controls intact.
Report native Windows rendering, hooks, COM, device and installer checks
separately from portable compilation and simulated execution.

## Decisions from spec review

An unresolved password probe cannot authorize offline parking or crash
recovery. Defer the automatic recovery permit and await the bounded verdict
in the Transcribing state before testing connectivity. On restart leave
unresolved audio available only for deliberate recovery. Test both outcomes
while offline, termination before the answer, and a late answer from the
previous session. Lock also changes finalizing and transcribing work to
copy-only. Shutdown cancels startup, recovery and pending drains.

| Provider | Required for an automatic resend in addition to the provider |
| --- | --- |
| Gemini | Original endpoint fingerprint |
| OpenRouter | Original model slug |
| Microsoft | Original resource fingerprint. Correcting a resource requires explicit Retry for bound rows. Legacy auth failures still respond to resource changes. |
| Other cloud and local engines | Existing provider rule |

The chosen model, languages and mode remain fixed within each request.
Only the most recent interruption waiting for a bound destination becomes
eligible on restoration. Older interruptions remain manual. Verify the
folder identity against the indexed row before dispatch. Failed manual
switches preserve the entire original row including its retry budget.
New credentials can release queued rows but invalidate pending sends from
earlier requests. Never follow redirects with authenticated speech requests.

Tone sends text to a second destination. On automatic recovery it requires
permission both at capture and at retry, with the same Gemini endpoint.
Legacy rows without that permission receive local corrections only.
Manual Retry uses the current choice. Test changing every one of these
settings, and inspect the request count and destination after relaunch.

G1, G2, G4–G10, Windows batch G11, G12 and O1–O8 apply. G3 is Live only.
Distinguish account action from daily quota and a dated retry. A relaunch
alone cannot lift a new daily quota or a server deadline. A changed
credential or a manual request can address an account block. Keep
subsecond precision and test a millisecond before, exactly at and after
the allowed instant.

Use the initial failing Windows probes and explicit cases as regression
targets. Compare model and implementation failures separately. Do not
remove negative controls when bringing a model up to date. A simulated
platform result leaves its native Windows check open.
