# Gemini transcription and Windows tone matching

Mac fixes implemented against `fec7e480b8ecdd5f455a983fe11ccff77fb44659`. Reviewed
2026-12-30 against the linked official references, both cores, app wiring,
shared vectors and existing scripted reproductions. Examples below are
synthetic. Windows changes remain proposed. No requests with user audio or credentials were made.

## Contracts to keep

- Google lists [Transcribe 1](https://aistudio.google.com/docs/models/gemini-transcribe-1)
  and [Transcribe Live 1](https://aistudio.google.com/docs/models/gemini-transcribe-live-1)
  as stable. The [lifecycle table](https://aistudio.google.com/docs/deprecations)
  gives no shutdown date for either or their 3.5 predecessors. Keep both
  defaults and explicit pins. Never substitute a different model automatically.
- Both apps use [Interactions](https://aistudio.google.com/api-reference/interactions-api/create-interaction)
  at `POST /v1beta/interactions` with `x-goog-api-key`, model
  `gemini-transcribe-1`, inline `audio/flac` and [`store:false`](https://aistudio.google.com/docs/interactions-overview#data-storage-retention)
  every round. Keep the 10-minute product cap. The model accepts up to
  eight hours. [Transcribe](https://aistudio.google.com/docs/transcribe)
  defaults to verbatim. Keep locale hints verbatim-only pending a reproducible
  check of the older Smart regression documented in `GeminiClient.swift`.
- Only macOS streams Gemini. Keep `gemini-transcribe-live-1` on
  `BidiGenerateContent`, manual activity start/end, 16 kHz PCM16,
  ten-minute session limit and same-service batch fallback. Only Windows
  runs optional [generateContent](https://aistudio.google.com/api-reference/generate-content)
  tone matching. [Flash-Lite 3.5](https://aistudio.google.com/docs/models/gemini-3.5-flash-lite)
  defaults to `minimal` thinking, supports the current [low thinking level](https://aistudio.google.com/docs/thinking)
  and deprecates custom sampling parameters. See G4.

## G1 · High · Reject malformed batch text before delivery

`GeminiClient.parseInteraction/interactionText` and
`GeminiResponses.ParseInteraction/InteractionText` skip malformed parts.
A completed `model_output` with content
`[{"type":"text","text":"first"},{"type":"text","text":7}]`
becomes a complete “first”. With only the second part the answer becomes
empty and can enter silence handling. Swift and C# also differ when a
non-object appears inside an array.

Validate the complete array structure and every declared text block in
model output before committing that round, rejecting any malformed round
as retryable `.network` so Swift and C# shared vectors follow one rule.
The [schema](https://aistudio.google.com/api-reference/interactions-api/create-interaction)
requires a string for text. Ignore valid unrelated steps. Keep legitimately
empty output distinct from malformed data.

**Check.** Repeat with null, missing, numeric and non-object elements.
Both probes require a retryable `.network` error for a malformed first
round, even if the first text block is valid. A malformed continuation round
falls into `continuedInteraction`'s catch path and retains prior validated
rounds as partial. A valid retry inserts once. A repeated failure keeps
playable audio and inserts nothing. Keep explicit empty-string,
empty-content and tool-step controls.

## G2 · High · Classify errors before deciding what to retry

`GeminiClient.httpError` and `GeminiResponses.HttpError` promote a mention of
“API key” to authentication ahead of the [machine-readable code](https://aistudio.google.com/docs/api-errors).
A 429 `rate_limit_exceeded` saying “Too many requests for this API key”
therefore requests a new key. Both classify billing prerequisites as
daily quota, can send a project verification refusal to model settings,
and inspect only `errors[0]` on a failed interaction. Both Mac
`HistoryWindow.waitingTitle` and Windows `BackgroundNotices` /
`HistoryRowPresenter` promise tomorrow's retry even for exhausted credits.

Resolve explicit credential rejection and structured reasons first, then
specific codes, HTTP status and finally narrow prose fallbacks. Apply the
same policy to HTTP `error` and every entry of failed interaction
`errors[]` including URI codes, so a definite hard refusal is never hidden
behind an unknown earlier fault. Give billing, credit and project
restrictions a dedicated account-action failure class and persisted
`errorCode` (keeping `SessionMeta.currentSchemaVersion = 1` so older builds
still decode the row and offer manual Retry). Reuse this class for
[OpenRouter credit and budget issues](openrouter.md#o4--medium--explain-when-credit-and-budget-failures-can-clear). Update
`shared/vectors/gemini-errors.json`, `retry-disposition.json` and
`drain-triggers.json` together. On an active drain, halt with an account
notice. Leave remaining rows untouched. Exclude this code from `launch`, `networkRestored`, `transcriptionConfigChanged` and
Pacific midnight rollover, while retaining audio and allowing `apiKeyChanged`
or manual Retry. Keep [daily reset](https://aistudio.google.com/docs/rate-limits)
at Pacific midnight exclusive to daily quota. Preserve legacy rows.

**Check.** Run each case with and without “API key” in the message.
429 `rate_limit_exceeded` and `too_many_requests` throttle, 429
`quota_exceeded` waits for quota recovery, 402 `payment_required`, 400
`failed_precondition` and 403 `FREE_TIER_VERIFICATION_REQUIRED` prompt
account action. A 403 `API_KEY_SERVICE_BLOCKED` stays auth, a 404
`model_not_found` stays model access. Test `errors[]` with an unknown first
entry followed by `payment_required` or `authentication`. Test one queued
and one failed row across a simulated midnight, launch, reconnect, key
change and explicit Retry. No timer, launch or reconnect alone repairs
billing.

## G3 · High · Distinguish a Live clear from invalid or unfinished output

In `LiveProtocol.decode`, any SMART `inputTranscription` object whose text
cannot be read becomes a clear (reproduced client bug). [Live transcription](https://aistudio.google.com/docs/live-api/live-transcribe#voice-editing)
defines a clear for unset text. A present number or object violates the
schema. Reject the stream for a malformed final in either mode, even after
the end flag during the grace period. `LiveTranscriptionSession.recordFailure`
currently ignores failures once `turnEnded` is set.

**Conditional risk.** The [Live reference](https://aistudio.google.com/api-reference/live#BidiGenerateContentServerContent)
allows explicit `interactionStatus: IN_PROGRESS` alongside a turn flag.
Treat that as pending, including when a previous generation flag started
the grace timer. Wait for a terminal indication within the same eight-second
budget or use the recording. Keep the guide's legacy flag handling when
status is absent. Whether `gemini-transcribe-live-1` emits that combination
is unknown.

**Check.** Script both key spellings. SMART `{}` or `{"text":""}` clears
with matching bytes and no insertion. `{"text":7}` after a valid prefix
causes one batch fallback. Interim text never enters History. A pending
turn followed by a newer SMART final and idle completion uses only the
replacement. Pending through expiry falls back. Use an injected clock for
the 350 ms grace and eight-second budget. [The existing grace](../../../verification/lifecycle/README.md#the-remaining-live-ordering-risk)
covers the 250 ms regression. Google gives no maximum input delay, so an
otherwise valid final arriving after grace remains a risk.

## G4 · High · Accept only complete final tone output

Windows `GeminiResponses.ExtractText` rejects `SAFETY` but accepts
`MAX_TOKENS` and appends every part's text, including `thought:true`.
“Please bring the green notebook today” passes the overlap gate even
after losing “today”.
[Candidate finish reasons and Part fields](https://aistudio.google.com/api-reference/generate-content)
must be checked before `GeminiCleanupPass` evaluates meaning.

**Request change.** Windows `BuildCleanupBody` always sends `temperature: 0`.
Google's [sampling guidance](https://aistudio.google.com/docs/whats-new-gemini-3.6#sampling-parameter-deprecation)
deprecates the field on Flash-Lite 3.5. Remove it for the default cleanup
model. Update `GeminiGenerationConfig` and
`Cleanup_thinking_config_follows_the_model_generation`. For 3.5 Flash-Lite,
assert `thinkingLevel: "low"` and no temperature, top-p or top-k field.
Keep the existing 2.5 control. The [text guide](https://aistudio.google.com/docs/text-generation)
describes ignored in-range values. A successful response does not imply
deterministic generation. Use scripted replies for repeatable checks.

**Check.** Require a successful `STOP` and well-formed visible text.
For maximum tokens, policy stops, missing or unknown finish reason, bad
parts, no visible text or prompt blocking, return the original with local
Dictionary rules and no semantic gate trip. A thought followed by visible
text returns only the visible text. Mark successful test fixtures explicitly
`STOP`, including those in `CleanupVerificationTests`, so a parser rejection
cannot masquerade as a successful gate test. Update the Swift test-only
`extractText` oracle and `gemini-errors.json` together.

## G5 · High · Protect quantities and negation in Windows tone matching

`ValidationGate.Validate` uses text similarity and `LostNegation` uses sets.
[Existing scripted cases](../../../verification/text/README.md#windows-optional-cleanup-can-change-meaning)
show that the inserted text can change a sign, currency or value, or
reverse one of several negated clauses. Compare ordered explicit numeric
tokens including signs, decimal parts and units, and preserve negation
occurrences attached to their clauses. Allow established number-word
formatting and explicit corrections. Fall back to the raw text with
Dictionary rules on an uncertain change.

**Check.** In `CleanupVerificationTests`, all 56 unequal numeric pairs and
all 38 changed negation cases must fall back. The 24 unchanged controls
must take the accepted path. Check gate verdict, insertion, both History
fields and three genuine trips in a rolling day. Keep the known-good
multilingual corrections in [the cleanup corpus](../../../shared/eval/README.md)
accepted. Update the Swift test oracle and `validation-gate.json` first.

## G6 · High · Keep optional tone failures from losing a finished transcript

Windows `EngineTranscriptionService` calls `_hasGeminiKey()` after decoding.
`CredentialManagerSecretStore.Has/Read` can throw `Win32Exception`.
`GeminiCleanupPass` only catches `TranscriptionException`. A key lookup
failure here or during cleanup can fail the entire dictation. A missing
key can also leave a request without its header. Both services append
the cleanup model ID even when cleanup fell back.

Translate secret-store failures in `WhisperJotServices`. Require a current
nonempty key before every Google send, including Live and key validation
(rejecting an empty key locally with zero network requests). For optional
tone, use one fallible credential lookup at send time, return the raw
result on missing or unreadable credentials and record the cleanup model
only when its answer was used. For mandatory transcription, distinguish a
missing/empty key (`.auth` locally with audio retained) from an unreadable
Windows Credential Manager (`Win32Exception` other than `ERROR_NOT_FOUND`),
keeping audio recoverable without misdirecting the user to replace a valid
key. Preserve cancellation and partial markers. Keep OS types outside Core.

**Check.** The client probes reproduce a keyless send. Also script missing,
unreadable and removed credentials after a
successful local or remote decode. Expect no keyless upload, one corrected
raw insertion and no cleanup suffix. A mandatory transcription with a
missing key reports auth with audio retained. An unreadable secret store
retains audio without claiming the key was rejected. Empty-key validation
sends zero requests. Caller cancellation inserts nothing. A successful tone
answer alone adds the model suffix.

## G7 · High · Bound actual bytes and preserve words across audio cuts

The [audio guide](https://aistudio.google.com/docs/audio) specifies 20 MB
total. The [input comparison](https://aistudio.google.com/docs/file-input-methods)
says 100 MB. Keep the app's 20,000,000-byte limit pending clarification.
Windows `BuildInteractionsBody` serializes base64 as a string. Escaped plus
signs grew the [450-second fixture](../../../verification/encoding/README.md#windows-gemini-request-size)
to 20,721,742 bytes. Larger FLAC files fail preflight because Windows
encodes once. Swift `GeminiTranscriptionService.inlineParts` splits a long
recording, but a second part throwing discards the first part's text.
One part's verbatim resend can also change the next part's Smart setting.

Use direct base64 byte serialization on Windows and check final UTF-8 bytes
on both clients, including continuation tokens and overrides. Refuse an
oversized first round before upload and skip hint retries. If an oversized
continuation token pushes a later round past the cap after valid
words arrived, salvage the prior words as partial (otherwise refuse as a
limit error). Port the quiet midpoint split to Windows. Keep one original
recording, no Files API, a fresh selected mode per part and accurate
mixed-mode metadata. Preserve validated words as partial if a subsequent
part cannot finish. Propagate cancellation. Apply Windows optional tone
matching (when enabled) and local Dictionary replacements once after
joining, preserving `isPartial`.

**Check.** Reuse `EncodingVerificationTests` with seed 73 at 450 seconds
and the 600-second quiet-cut fixture. Concatenated decoded samples must
match all 9,600,000 source samples in the latter. No round exceeds the cap.
Simulate exact-cap and one-byte-over bodies, including an oversized resume
token. Script success then empty twice, offline, timeout, malformed reply
or explicit cancel. Partial results retain audio even with immediate purge,
warn and suppress automatic submission. Cancellation never inserts. Two
successes join once. Correct the ten-minute guarantee in `windows/README.md`.

## G8 · High · Share one continuation deadline and honor cancellation

Windows `GeminiClient.PostAsync` waits on any short 429 before classifying it,
then restarts the full timer. `TranscribeInteractionAsync` can consume a
buffered response after cancellation or expiry (`HttpTransport.SendAsync`
does not recheck deadline expiry after an uncooperative handler returns).
Its ASCII boundary check also inserts a space into decomposed “café”.
Mac already uses `ContinuousClock`, `waitsOnce` classification, wake-after-deadline
checks and grapheme-cluster joining. Both transports still need to reject
a buffered reply arriving at or after deadline expiry.
[Continuation replays](../../../verification/continuation/README.md)
and [timing replays](../../../verification/timing/README.md) cover these paths.

**Check.** Use monotonic elapsed time and `FakeTimeProvider`. With a 32 s
budget, prefix at 29 s and a 4 s wait, stop after two requests with a partial
prefix. No resend on daily quota even with zero delay. A transient wait
must fit both before sleep and on wake. A 2 s wait cannot extend the 1.5 s
cleanup budget. Check cancellation before sending and after receiving in
each of five rounds, ahead of salvage. Expiry at 32,000 ms preserves only
earlier rounds. Match Swift's whole-character boundary for `caf` plus either
U+00E9 or U+0065 U+0301. Keep the opaque continuation token unchanged.
Google does not settle whether a resumed transcription returns cumulative
text. Retain the current delta assumption and avoid deduplicating speech.

## G9 · Medium · Retry only when a hint can change the outcome

Windows `GeminiTranscriptionService` decides retries from raw preferences
before `BuildTranscriptionConfig` maps them. Swift Live setup retry checks
raw codes too. Both batch pipelines can mistake an HTTP 413 or 501 for a
bad hint. Windows does the same for 415 (Mac already wraps 415 via
`AudioLimits.unsupportedMedia`). The Windows nested Dictionary catch also
omits its limit check. Use one effective hint plan per request and classify
permanent audio and unsupported-operation errors before entering either
fallback. Keep a successful hint-free retry as the only evidence for
suppressing a rejected Dictionary snapshot. Aligning Windows' generic
100-term, 2,048-byte limit with Swift's Gemini-specific 1,000 terms and
8,192 bytes for audio only (keeping the tone cleanup prompt at 100 / 2,048)
is an optional change within Google's allowance.

**Check.** Replay [the hint matrix](../../../verification/hints/README.md).
For every nonempty subset of `cy si ta ur`, a bare verbatim HTTP 400 or a
bare Live setup close 1007 causes no identical hint retry. A Smart second
chance remains Smart. For `en fa` the second chance sends verbatim
`en-US fa-IR`. Inject 413, 415, 501 and daily quota at each of six hint
profiles. No further profile or Dictionary suppression follows. Test 101
short terms, 1,000/1,001 terms and UTF-8 byte boundaries with starred terms.
The synthetic 180-send ceiling per part includes independent outer retries.
Keep this measurable and distinguish it from the per-interaction deadline.

## G10 · Medium · Report what key checks establish

`validateKey` and `ValidateKeyAsync` accept any 200, including HTML.
[Listing models](https://aistudio.google.com/api-reference/models/list-models)
with `pageSize=1` [cannot establish billing or inference access](https://aistudio.google.com/docs/troubleshooting#project-unavailable).
Mac Settings and Windows `TranscriptionPage` imply a working service.
Mac onboarding attributes any model metadata 403/404 to Google access,
even on a custom gateway.

**Check.** A recognizable listing indicates a checked key only. HTML,
malformed JSON, timeout, 408, 429 and 5xx are inconclusive. Keep the
existing unverified save path. An explicit rejection preserves the old key.
For an immediate 401 explain that [new auth keys](https://aistudio.google.com/docs/api-key)
can take a minute to activate. A model lookup refusal names the configured
host and model without promising an inference verdict. No billed probe.
Changing endpoint while checking invalidates the result and prevents saving
it against another destination.

## G11 · High · Keep authorization tied to the selected destination

- Mac `SettingsStore.transcriptionProvider` converts an unknown stored value
  to Gemini even though `onboardingProvider` rejects it (reproduced client
  bug). A completed setup with a legacy Google key can therefore send a new
  dictation to Google after a downgrade or unrecognized preference. Use the
  validated choice for capture, Live, batch, retry and recovery. With stored
  `future` and a Google key, require zero sends and an actionable selection
  prompt. Preserve the absent-preference legacy migration and explicit
  Gemini control. (Downgrading *to* an already-shipped macOS build at
  `fec7e480` is handled separately by the TinyASR preference encoding in
  [telegram.md](telegram.md#t4--blocker--preserve-local-routing-across-upgrades-and-retries).)
- Windows `PrivacySummary.For` always names Google for tone, even when
  `GeminiConfig.Endpoint` points elsewhere. `AdvancedPage.OnApply` writes
  Gemini fields and the provider override in two steps and `JsonDocumentFile.Update`
  swallows write errors, so it can
  [partly save a configuration](../../../verification/preferences/README.md#an-advanced-change-can-be-only-partly-saved)
  and still report success. Persist one validated change with a fallible
  write result and explicit failure feedback. Display the effective gateway
  for key checks, audio, transcript and hints. For
  `https://gateway.example:8443/prefix`, test Gemini and a local provider
  with tone off/on. Only enabled tone sends local text. A refused write
  cannot report success. Include the gateway in Windows privacy docs.
  Separately, explain Smart voice edits in `DictationPage`.
- A Live session captures config before batch fallback rereads it.
  Capture the destination and an in-memory credential version for the
  active request. Keep credentials out of History. On endpoint or key changes, halt further sends under the stale
  configuration and retain audio for explicit retry. Test a gateway switch
  or key replacement between Live failure and fallback, during a
  continuation and during Windows tone matching.
- **Conditional risk (redirects).** Windows' default [automatic redirects](https://learn.microsoft.com/en-us/dotnet/api/system.net.http.socketshttphandler.allowautoredirect?view=net-10.0)
  retain custom headers such as `x-goog-api-key`. Apple exposes
  [redirect decisions](https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession%28_%3Atask%3Awillperformhttpredirection%3Anewrequest%3Acompletionhandler%3A%29)
  for ephemeral sessions (both HTTP and `WebSocketTransport`). Neither
  client enforces a destination check. Refuse cross-origin redirects on
  authenticated requests. Script 302, 307 and 308 to another authority and
  verify zero downstream requests. No actual provider redirect or Apple
  header forwarding was observed. Leave model-download CDN handling separate.

## G12 · High · Keep provider echoes out of logs and saved errors

`GeminiClient.mapInteractionStatus` logs unknown status and code publicly.
`EngineHTTP.withTransientRetry` logs the whole error publicly, which can
include response text (shared with OpenRouter O8). Both cores can persist
verbatim bad-request and model error details into `SessionMeta.errorMessage`
and surface raw provider rejection messages in UI. A server echo could
therefore retain a screen term or credential outside its intended lifetime.

**Check.** Map known codes to local remediation text and redact unknown
provider values (`message`, `code`, `status`) before logging, display or
persistence, while preserving locally generated `AudioLimits` messages
(which `isLimitMessage` / `IsLimit` checks) and mapped local guidance.
Feed unique synthetic markers in a failed interaction, unknown status,
HTTP 400/404 message and validation refusal. Assert no markers in exported
logs, History metadata or UI errors, while failure class, retry
eligibility and useful guidance remain intact.

## Verification boundary

The [Mac contract tests](../../../macos/JotCore/Tests/JotCoreTests/ProviderContractVerificationTests.swift)
and [batch tests](../../../macos/JotCore/Tests/JotCoreTests/GeminiBatchContractTests.swift)
cover malformed replies, authorization changes, quotas and partial recovery.
Windows examples remain acceptance criteria. Use `ScriptedReplies`, `LiveTransport`,
`RecordingHandler` and isolated settings and History. Include Swift `EndToEndDictationTests` and Windows
`CoordinatorHarness` for word loss. Regenerate shared cases from Swift
with `JOT_WRITE_VECTORS=1 swift test --package-path macos/JotCore --filter SharedVector`
when implementing shared rules. Replay them in C# and run the focused
explicit suites linked above. `GeminiWire.cs` mentions a nonexistent
`gemini-requests.json`. Add shared full request fixtures covering model,
endpoint path, header names, decoded FLAC, mode, hints, token and storage,
or correct the comment to name the separate native tests.

Offline tests establish client behavior for supplied inputs. Recognition
quality, actual service timing, undocumented continuation behavior and
gateway-specific access remain unverified.
