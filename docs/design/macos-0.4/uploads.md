# Mac 0.4 • Cloud request boundaries

## U1. A removed key can leave an upload enabled

**High.** Clear a Microsoft, Meta, OpenAI, xAI or ElevenLabs key after
recording starts or before a queued row runs. Each engine supplies an
empty header dictionary on a missing key. [EngineHTTP](../../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
still constructs the POST with the full recording. Microsoft and xAI
[Live setup](../../../macos/JotCore/Sources/TranscriptionClient/Engines/ProviderServices.swift)
can similarly construct an empty credential after their presence check.

Authenticate before each new audio request, including second chances and
transient retries. An absent, blank or malformed key must fail locally
with an actionable authorization failure. Never start a new Live connection
without a key. Revoking or replacing a key during a Live connection stops
future use of that connection. A new request to a fixed host can use a
replacement key, subject to the existing stricter consent checks on
configurable targets. Keep the [Azure resource check](azure.md), Gemini
gateway and OpenRouter model binding intact. An already dispatched
request cannot be undone. Reject redirects for fixed Live endpoints.
Allow existing unauthenticated public catalog reads. Do not retain keys
in History, logs, test snapshots or failure messages.

**Checks.** With fake keys and local interceptors, observe zero HTTP or
socket starts on missing, blank or line-breaking credentials. Revoke a
key between two attempts. Confirm correct header names on successful
controls, a stable History row on refusal and eligibility on explicit
credential repair. Cover the actual production adapters. A synthetic
request with a missing auth header must fail the acceptance check.

## U2. A rejected upload can persist private hints or resend invalid media

**High.** Have a scripted endpoint echo a synthetic screen hint in a 400
or 404 message. The multipart error path can save it as the recording's
error detail. With vocabulary or language hints enabled a 413 or 415
[can trigger another upload](../../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineTranscriptionService.swift)
of the same unacceptable recording.

Retain each vendor's classification of billing, authentication, rate limits
and other structured errors. Use local, actionable text for upload failures
before they escape the transport. Keep arbitrary server prose out of History
and notices. Map a size or media refusal to the existing terminal media
category. A legitimate hint rejection must still be able to remove the
offending option. No wire-format change or new provider.

**Checks.** Cross enabled and disabled language and vocabulary hints with
413 and 415. Assert one request for each media refusal, a recoverable
recording and no secret marker in the surfaced error or reopened History.
Include a 400 that succeeds without hints, a 404 and the existing status
vectors. Model send permission and the retry count over the finite set of
credential, response and hint combinations. Make empty credentials or
ordinary hint fallback on a 415 produce a counterexample.

The checks establish which requests the app authorizes and what its error
paths persist. They make no assumption that a service honors a particular
retention policy or that macOS can recall in-flight data.

## Decisions from review

Treat all seven cloud credentials as opaque printable ASCII after
trimming surrounding whitespace. Refuse internal whitespace, control
characters and non-ASCII input at the header boundary, including key
checks. Catalog reads remain public. OpenRouter retains its credential
generation check as well as model binding. Only Meta, OpenAI, xAI and
ElevenLabs may read a replacement credential on a fresh fixed-host batch
attempt. A socket must still belong to its original key generation.

The [Grok speech guide](https://docs.grok.com/developers/model-capabilities/audio/speech-to-text)
showed `api.grok.com` on 2026-12-31. The provider's
[authentication guide](https://docs.grok.com/developers/advanced-api-usage/mtls)
also refers to the previous `api.x.ai` base. Keep the existing, disclosed
`api.x.ai` host on both platforms. This review exercised the HTTP and
socket request shapes locally. It did not confirm live access on either
host or authorize changing where existing users send audio.

Preserve pure vendor classifiers and shared status vectors. Apply local
guidance when constructing the outward error, after classification.
Include structured key-related 400s, Meta 406, 422, Azure's local region
list for 404, and rejected key-check messages. Exercise both levels of
hint fallback together, including the four-attempt counterexample. Verify
ordinary fallback and 413/415 classification independently of redaction.
