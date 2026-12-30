# OpenRouter transcription fixes

Mac fixes implemented against `fec7e480b8ecdd5f455a983fe11ccff77fb44659`. Checked
2026-12-30. These findings come from tracing both clients and reading
OpenRouter's published contracts and public metadata. No authenticated
request or recording went to OpenRouter. The checks below specify the
desired behavior. Windows changes remain proposed.

The shared starting points are [OpenRouter in Swift](../../../macos/JotCore/Sources/TranscriptionClient/Engines/OpenRouterEngine.swift)
and [OpenRouter in C#](../../../windows/src/WhisperJot.Core/Transcription/OpenRouterEngine.cs).
Keep the existing `openRouter` provider ID and `openrouter-api-key` account.

## What still matches

The [STT guide](https://openrouter.ai/docs/guides/overview/multimodal/stt)
and [Create transcription](https://openrouter.ai/docs/api/api-reference/stt/create-transcription)
support the current bearer-authenticated `POST /api/v1/audio/transcriptions`
on `openrouter.ai`. Pin one multipart `file`, a qualified `model`,
`response_format=json`, repeated `keyterms[]` parts and optional ISO 639-1
`language` for exactly one selected language. Assert no language for zero or
two selections. Keep the 100-term product cap, one-line filtering and
100 UTF-16 unit ceiling. The API allows up to 1,000 terms, with potentially
lower upstream limits. Read the top-level string `text`, ignoring `usage`.

The guide says 25 MB for multipart. The reference also mentions up to 70 MB
on some offloaded routes. Neither establishes the precise byte boundary for
every provider. A normal ten-minute mono 16 kHz PCM16 WAV is 19,200,044 bytes,
below either interpretation of 25 MB. Keep the conservative upload check and
test the existing local boundary of 26,148,864 audio bytes and one byte over.
Avoid promising all models accept ten minutes. The guide's 60 seconds
concerns upstream processing time.

## O1 · High · Keep one model through a dictation

**Evidence.** In [Windows service wiring](../../../windows/src/WhisperJot.Platform.Windows/WhisperJotServices.cs)
the encoder and engine read Settings separately. Switching from Google
to OpenAI during encoding produces a request naming OpenAI with Google's
FLAC. Four of nine ordered pairs disagree with the format rule in the
[existing reproduction](../../../verification/encoding/README.md#a-windows-openrouter-model-switch-can-change-the-required-format).
This demonstrates a client mismatch. Provider rejection is unproven.

In both [Swift](../../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineTranscriptionService.swift)
and [C#](../../../windows/src/WhisperJot.Core/Transcription/EngineTranscriptionService.cs),
a retry can read a different model and the result reads the model again
after awaiting the response. The same audio can reach another upstream
company or History can name a model that never heard it. The saved
`SessionMeta.provider` protects the OpenRouter service boundary only.

**Change.** Capture the resolved OpenRouter slug once with the provider at
dictation start (in `DictationCoordinator` at key-down, persisted alongside
`SessionMeta.provider`). Pass it through `DictationContext`. Use the same
rule when the user presses Retry. For a service call without a captured
selection, resolve it once upon entry. Bind that value in Swift's
`forRequest` path while retaining the shared HTTP client and refusal cache.
In Windows Core create the encoder and engine for this request from the
same immutable selection. Keep key lookup at send time. Use the bound slug
for encoding, fallbacks, model errors, the successful result and any
cleanup suffix.

**Proposed privacy decision.** Save the resolved requested slug in a new
optional `SessionMeta` field (separate from the result's `modelID`),
keeping `SessionMeta.currentSchemaVersion = 1` so older builds ignore the
unknown key and older rows decode it as absent. For new queued or
interrupted rows, enforce the slug match in both `RetryQueue` and
`RecoveryScanner`. Skip automatic upload while the selected slug differs.
Show the model required in `HistoryWindow.waitingTitle` and
`HistoryRowPresenter.For`. Drain when the user switches back to that slug.
Explain that manual Retry uses today's model. A failed manual Retry must preserve the original target. Older rows
with no slug retain the existing service-only rule. State that exception in
[Privacy](../../PRIVACY.md). A slug fixes the model, while
[OpenRouter routing](https://openrouter.ai/docs/guides/routing/provider-selection)
still determines its serving endpoint. Keep account routing preferences
intact.

**Offline check.** The current probes reproduce the model change on Mac
and the upload format mismatch on Windows. The queue checks below test
the proposed privacy rule.
Enumerate all pairs of Google, OpenAI and Grok. Switch at key-up, during
encode, during an HTTP 400 fallback and just before a 200 completes. Assert
every part's slug, filename, MIME, magic bytes (`fLaC` or `RIFF`), decoded
samples and History model match the start. The next dictation uses the new
slug. Repeat with a queued row and an interrupted crash-recovery row,
relaunch, changed picker, switch-back drain and manual Retry. Check zero
automatic sends across a slug change, one automatic send upon switching
back to the original slug, one manual send to the chosen slug, and the
legacy no-slug case separately.

## O2 · High · Check the role of the key

**Evidence.** Both `validateKey` methods accept any HTTP 200 from
`GET /api/v1/key`. The Windows test
`EngineHttpTests.OpenRouter_key_check_reads_the_key_alone` even expects
a 200 with a 401 error body to validate. [Limits](https://openrouter.ai/docs/api_reference/limits)
confirms that management keys can retrieve their own metadata.
[Authentication](https://openrouter.ai/docs/api_reference/authentication)
says they share the ordinary key format and directs inference clients to
use standard keys. A management key can replace a working key and appear
ready for dictation.

**Change and checks.** Use `EngineHTTP.validateKey(on200:)` and the matching
C# validation branch to read the [current key](https://openrouter.ai/docs/api/api-reference/api-keys/get-current-api-key)
response. Run one bearer-authenticated GET for each fixture, with no model
probe, audio, billing lookup or saved metadata.

| Response | Expected verdict and effect |
|---|---|
| 200 with `{"data":{"is_management_key":false}}` | Valid even when `limit_remaining` is zero or an Advanced model is missing. Confirm only key verification. |
| 200 with either `data.is_management_key` or deprecated `data.is_provisioning_key` true | Return `rejected` with “Use a standard OpenRouter API key.” Preserve the old key and skip queue activation. |
| 200 with just the deprecated flag false | Accept for legacy compatibility. |
| 200 HTML, error envelope, missing or ill-typed role | Return `unreachable`. Never show a success checkmark. Preserve existing save-with-warning behavior for unverified keys. |
| 401 versus 408, 429, 5xx or timeout | Reject 401, report the rest as unverified. |

Use strict JSON booleans. In Swift, use `JSONDecoder` or check
`CFBooleanGetTypeID`. Casting with `as? Bool` after `JSONSerialization`
can accept numeric `0` and `1`. If either role flag is
boolean `true`, rejection wins even if the other flag is `false` or absent.
If either flag is present with a non-boolean type (such as `0`, `1` or
`"false"`) and neither is boolean `true`, treat the body as malformed
(`unreachable`). Drive Settings and onboarding decisions with a fake
secret store. A cancelled or superseded check cannot save. Exclude key
labels and raw metadata from messages and logs.

## O3 · High · Honor retry timing through every layer

**Evidence.** Both `waitsForRetryAfter` rules exclude every 503. With
`Service temporarily unavailable` and `Retry-After: 4`, the generic network
retry fires after 500 ms. This violates [OpenRouter's retry guidance](https://openrouter.ai/docs/api_reference/errors-and-debugging#retry-after-header).
The [Windows transport](../../../windows/src/WhisperJot.Core/Transcription/EngineHttp.cs)
also calls the send routine with zero time after a late wake. The
[Swift transport](../../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
already checks remaining time.

**Change.** Give the OpenRouter retry decision access to status, body,
headers (extending Windows `HttpReply`/`HttpTransport`, which currently
extracts only `Retry-After`, to surface `X-Should-Retry` and
`X-RateLimit-Reset`), monotonic budget and current UTC time. Route an
explicit 503 routing refusal to model settings. Honor an overload 503, a
429 or an in-flight 402 with a valid delay. For 429, respect
`X-Should-Retry: false` first. Stop inline and automatic queue retries
and retain audio for manual Retry in that case. Otherwise use `Retry-After`,
then `X-RateLimit-Reset` in epoch milliseconds. Ignore malformed or past
values. Do not parse the similarly named `-Requests` duration as an epoch.
[Capacity limits](https://openrouter.ai/docs/guides/features/guardrails/capacity-limits)
currently describe STT as requests per minute only. The false-header case
is defensive. The 503 behavior follows from the retry predicates. The
Windows clock test reproduces the late resend.

Allow one inline wait of at most eight seconds with strictly positive time
left after waking. For a deferred retry, retain the earliest retry time in
an optional UTC `SessionMeta` field (`currentSchemaVersion = 1` unchanged)
and check it on automatic drains, including `launch`. Re-evaluate on
`apiKeyChanged` and manual Retry. Use existing triggers. A handled wait or a future retry time must
suppress the outer 500 ms silent retry. Keep ordinary unhinted network
retry for a temporary 503. A 402 without an in-flight signal never earns
an inline wait.

**Offline check.** With fake time, a four-second 503 yields no request at
3,999 ms and exactly one resend at 4,000 ms. Nine seconds yields no inline
resend, including at the service layer. A routing refusal yields one
request and a model error. A 429 with a reset 2,000 ms ahead waits two
seconds. Add a conflicting false retry header and expect no retry.
Exercise a 32 s budget, first reply at 29 s,
one-second hint and wake 2,999, 3,000 or 3,001 ms later. Only the first
can send. Promote `TimingVerificationTests.A_late_wake_cannot_start_a_resend`.
Cancel during the wait and assert zero further dispatches.

## O4 · Medium · Explain when credit and budget failures can clear

**Evidence.** Under [OpenRouter's 403 rules](https://openrouter.ai/docs/api_reference/limits#handling-403-budget-errors),
`error.metadata.resets_at` is a UTC instant or null. Both engines reduce
these budgets and most 402s to daily quota. Both retry queues use Gemini's
Pacific day, and `HistoryWindow.waitingTitle` and `HistoryRowPresenter`
promise tomorrow. A lifetime cap or a zero balance may never reset.

**Change.** For OpenRouter keep the limit source, a validated UTC reset
instant when supplied and whether the next action requires credit or an
administrator. Persist only this optional retry metadata on `SessionMeta`
(`currentSchemaVersion = 1` unchanged). For a non-resetting 402 out-of-credits
or a 403 budget with `resets_at: null` (or missing/unparseable `resets_at`),
use the shared non-auto-draining account-action failure class (coordinated
with [google.md G2](google.md#g2--high--classify-errors-before-deciding-what-to-retry))
so automatic drains and midnight rollover do not replay it. For a valid
future `resets_at`, honor `now >= resetsAt` in recovery, presentation and
automatic drains, including `DrainTrigger.launch` (overriding the current
`mayLiftQuota` bypass on launch). On a new key (`apiKeyChanged`) or manual
Retry, re-evaluate with the user's current credentials. Preserve provider
and model checks and original retention rules. With no reset, show the
required action and allow explicit Retry. Do not promise a scheduled job.
Keep legacy rows readable and Gemini quota logic unchanged.

**Offline check.** Replay guardrail, workspace and key-limit 403s with a
reset at `2027-01-04T00:00:00Z`. A network event one millisecond before
sends nothing. At equality the row is eligible. Repeat with a null reset,
missing metadata and a plain out-of-credit 402. No tomorrow promise or
automatic daily replay. Preserve transient in-flight 402s and the
`weight_exceeds_budget` model/credit remedy without a wait.

## O5 · Medium · Bound hint retries and avoid disabling valid terms

**Evidence.** `SpokenLanguages.sending`, the engine and the service each
retry independently. The scripted 413 and 415 responses with one language
and one term each caused four uploads on both platforms. Replying 502 throughout with a term also
causes four sends as the engine and generic transient retry repeat the
pair. Because `SpokenLanguages.sending` sits inside `OpenRouterEngine.send`,
a model-unsupported keyterm 400 with a language hint also drops `language`
before dropping `keyterms[]`. Any bad request mentioning “keyterm” disables
terms for that model until relaunch, even a complaint about a single term
(reproduced with a synthetic per-term error). The [STT reference](https://openrouter.ai/docs/api/api-reference/stt/create-transcription)
distinguishes unsupported keyterms from per-term limits.

**Change.** Make one Core retry decision per actual field set. Preserve the
status through classification. Stop on 413 or unsupported media (415),
retain manually retryable audio and give a size or format remedy. For
explicit keyterm refusal, remove only terms first. For explicit language
refusal, remove only language first. Preserve generic 400 recovery across
remaining distinct combinations. Never retry by dropping an absent field.
A 502 may use the one transient retry without terms. Share this allowance
with the service. Cache only a clear model-wide refusal after a successful
fallback, scoped to the model and current credentials. Invalidate on key
change without retaining the key. Local Dictionary replacements still apply.

**Offline check.** Use `en` and `Kubernetes`. Assert one POST for persistent
413 or 415, two for persistent 502, and at most four distinct field sets
for ambiguous 400s. A named unsupported-model 400 then success sends
`[language + terms, language]`, then `[language]` on the next dictation.
For `keyterms[0] is too long`, the next dictation sends a valid new term.
Exercise empty and filtered lists, credential replacement, failed fallback
and a second model. No response should insert twice.

## O6 · Medium · Keep batch-only variants out of synchronous uploads

**Evidence.** Both Advanced fields allow
`mistralai/voxtral-mini-transcribe-3-1:batch`. The [public model list](https://openrouter.ai/api/v1/models?output_modalities=transcription)
lists only `/api/v1/batches` for this variant. The apps send it to the
synchronous endpoint. The exact server error was not tested.

**Change and checks.** Separate slug syntax from synchronous eligibility
(matching the `:batch` suffix case-insensitively). Reject a new batch-only
choice at Apply with an explanation. A saved batch-only override stays
visible and fails locally with a model error, zero uploads and recoverable
audio. Simply tightening `modelProblem` would silently fall back to Google
via Swift's `SettingsStore.modelOverride` or C#'s `ResolveModel`. Preserve
the existing blank-to-default behavior. Check the batch slug (and `:BATCH`),
its ordinary counterpart, `vendor/model:free`, an unlisted private slug
and blank on both platforms. Restrict the picker and Advanced guidance to
synchronous transcription models. The public catalog excludes private and
BYOK-only entries, so absence alone cannot invalidate a pin.

## O7 · Low · Keep the picker accurate and resilient

**Evidence.** Both offered-model comments say Scribe v3 is absent. The
[dedicated STT catalog](https://openrouter.ai/api/v1/audio/transcriptions/models)
lists [ElevenLabs Scribe v3](https://openrouter.ai/api/v1/audio/transcriptions/models/elevenlabs/scribe-v3)
with JSON and keyterms. Both catalogs still list all five current choices,
including `google/gemini-3.5-transcribe`. Neither lists
`google/gemini-transcribe-1`. Leave the default alone. The broader models
endpoint remains documented. The two clients also disagree on a mixed
array containing a non-object. Swift drops the list in both
`OpenRouter.catalog(from:)` and `CatalogCache.fetch` (both cast `data` as
`[[String: Any]]`) and Windows skips the bad entry. Both keep duplicate
entries. Windows hides the selected pin when the list is empty.

**Change and checks.** Correct the comments. Treat adding Scribe v3 as
an optional addition under the existing curated policy. If enabled, add its exact slug to both lists, verify WAV and
repeated terms, and add ElevenLabs to the OpenRouter row in
[Privacy](../../PRIVACY.md). A public listing alone cannot establish
successful authenticated transcription.

Update both `OpenRouter.catalog(from:)` and macOS `CatalogCache.fetch` to
accept `[Any]` for `data` and filter valid objects. Replay a public catalog
with and without Scribe v3, an unknown model, a duplicate ID, a null entry
and a missing name. Keep the first valid entry per offered ID, fall back
to its ID for the name and sort identically. Keep the selected slug
visible on failure with the picker disabled. Use an unauthenticated GET
only when OpenRouter setup is open. Do not cache failures. Never change
selection during refresh. Exclude the batch variants in O6. Keep these
tests offline with small saved examples.

## O8 · Medium · Keep untrusted error details out of public retry logs

**Evidence.** In Swift, `EngineHTTP.standardError` maps an unknown status
such as 418 with a server message to `.network(message)`.
`withTransientRetry` then logs the entire error with public visibility
(the same shared Swift `EngineHTTP.withTransientRetry` path as
[google.md G12](google.md#g12--high--keep-provider-echoes-out-of-logs-and-saved-errors)).
The private first log does not protect the retry log. This is a reachable
logging path under a scripted response, with no evidence of real leaked
data. Windows `TranscriptionLog.RetryingAfter` records only the kind.

**Change and checks.** Log the stable class and numeric status only.
Inject HTTP 418 with `{"error":{"message":"PRIVATE_FIXTURE"}}`.
Capture the formatted retry event and assert that the sentinel, raw
body, hints and credential are absent. Verify the retry still runs.

## Conditional checks for the HTTP boundary

These are defensive requirements. Neither scenario was observed from
OpenRouter.

**Contradictory replies.** Test 200 with a non-null `error` beside
`text`. Both parsers currently accept the text. Reject the contradictory
response as unparseable, preserve audio on repeated failure and never
insert partial words. OpenRouter documents in-body errors for generation
APIs. The STT reference does not establish that it sends this combination.
Keep ordinary `{"text":""}` on the existing silence path and malformed,
missing or non-string text on the retryable path.

**Redirects.** The ephemeral Swift session has no redirect delegate and
Windows uses the [default redirect setting](https://learn.microsoft.com/en-us/dotnet/api/system.net.http.socketshttphandler.allowautoredirect?view=net-10.0).
Clearing an authorization header does not protect the request body on
a [method-preserving redirect](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.4.8).
Refuse unexpected redirects before forwarding a transcript request or
key probe using the [Swift redirect callback](https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession%28_%3Atask%3Awillperformhttpredirection%3Anewrequest%3Acompletionhandler%3A%29)
and a Windows handler with automatic redirection disabled. Keep model
downloads separate. Script cross-origin 307 and 308 replies with synthetic
audio and assert zero requests to the second origin, no success verdict
and recoverable audio.

## Verification when implementing

The [Mac contract tests](../../../macos/JotCore/Tests/JotCoreTests/ProviderContractVerificationTests.swift)
and [policy tests](../../../macos/JotCore/Tests/JotCoreTests/OpenRouterPolicyTests.swift)
cover the O2 key roles, O5 term refusals and upload counts, O6
Advanced validation, O7 null and duplicate handling, and contradictory
replies. Swift also checks O1 model identity. O8 still needs a dedicated
log-redaction test.

Use `ScriptedReplies` and `RecordingHandler` against the real services,
an injected clock and temporary audio. Assert the sequence and count of
uploads as well as the final result. Extend
[the Swift vectors](../../../macos/JotCore/Tests/JotCoreTests/SharedVectorTranscriptionTests.swift)
and [the Windows replay](../../../windows/tests/WhisperJot.Core.Tests/Transcription/TranscriptionVectorTests.cs)
for shared rules, including the negative cases above. Add queue tests for
O1, O3 and O4 and end-to-end insertion and audio-retention checks for O5
and O8. Regenerate vectors only after changing Swift. A live model list
is evidence for the audit, never the expected result of an offline test.
