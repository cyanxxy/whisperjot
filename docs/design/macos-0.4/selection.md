# Mac 0.4 • Selecting a transcription service

## R1. Setup can say “Choose a service” while recording for Gemini

**High.** Clear the provider preference on a fresh install without a legacy
Gemini key. Skip service setup, grant the two permissions and press the
shortcut. The [picker default](../../../macos/JotCore/Sources/Settings/SettingsStore.swift)
can admit a new recording and write Gemini into its metadata even though
the menu says no service was chosen.

Use one effective selection for foreground capture, manual Retry, recovery
and queue admission in the shipping app. At first launch with no selection
and no inherited key, refuse before creating a folder or opening the mic.
Show the existing service choice instruction. A legacy Gemini key is a
real selection. Keep the picker default, explicit choices including an
unavailable service, unknown raw values and local downgrade markers
distinct. Never query secret bytes to resolve the legacy case.

Two answers must not be merged into one. *Unset* means nobody chose, so
the menu asks for a service and no error banner appears. *Unavailable*
means a saved choice this version can't use, so both windows show the
banner. `SettingsStore.serviceChoice` returns which one applies, or the
chosen service. `selectedProvider` keeps the Gemini default for the picker,
and `onboardingProvider` has the effective choice. The coordinator, queue,
scanner and manual Retry all receive `SettingsStore.chosenProvider`.
A Gemini key that this build can see but not read still counts as chosen.

The choice takes its defaults and key presence as arguments, so tests
never need the user's settings or Keychain.

**Checks.** With isolated defaults and simulated Keychain presence, cross
missing, invalid, explicit and downgraded choices with key presence. Drive
a press, a manual retry, a recovered row and a queued row. Check the
number of folders and service calls, the provider identity, and the menu.
The counterexample must exercise the same closure the app uses.

## R2. A rejected Microsoft key can change a working resource

**High.** In [Settings](../../../macos/App/Sources/Windows/SettingsWindow.swift)
replace a working resource and key. Moving focus, leaving the view or
clicking Save & Check can persist the resource first. A rejection can
leave the new host active with the old key and start a queue drain.

Treat a new resource and candidate key as drafts. Validate that pair.
A rejected, superseded or cancelled check, a changed draft, or a failed
Keychain save leaves the working pair and retry authorization unchanged.
Successful saving commits the pair on the owner before letting callbacks
use it. Keep the existing explicit offline-save behavior and tell the
user it is unverified. An intentional resource-only correction with a
saved key still needs a clear action. No implicit commit on focus loss or
disappearance. Keep the separate Live deployment editable. A pending
check may never override a later setting or key removal, including a save
from [onboarding](../../../macos/App/Sources/Windows/OnboardingService.swift).

Both windows use the same `CredentialSave` model.

- **Key and resource.** Check the typed pair together. Store the key first,
  because only the Keychain can refuse, then the resource. Nothing awaits
  between them, and one notification follows once both are in place.
- **Resource only.** Save & Check is enabled when the resource differs and
  a key is saved. Check the saved key against the new resource. A rejection
  or an unreadable key stores nothing. No answer stores the resource and
  says it is unverified. The key is not written again.
- **Later choices win.** Cancelling, editing a field, closing the page,
  switching service, replacing or removing the key, changing the stored
  resource and pressing Save in the other window all supersede a check in
  progress. For Gemini, so does changing the endpoint or model.
- **Other windows' text.** A draft that isn't saved is labelled as such.

**Checks.** With a fake validator and secret store, exercise both settings
paths with accepted, rejected, offline, cancelled and refused saves. Pause
validation and edit each field, switch provider, replace or remove the
key. Record observable resource and key generations and drain triggers.
Only a committed choice can start new requests. A negative control commits
the resource at the first focus change.

## R3. Menu readiness and retry can diverge from the selected service

**High.** A stored OpenRouter batch-only model can produce a Ready menu.
Selecting an uninstalled Apple Speech language starts a retry before
asset readiness is known. A no-download install can skip notifying the
app. A key change for another service or a Parakeet vocabulary update
can dismiss an unresolved cloud error and run the wrong queue.

- Use the selected provider and validate its model before advertising
  readiness. For Apple Speech require an installed, resolved language.
  Check readiness again when the install request is unnecessary. Do not
  announce completion if the language is still unavailable. Ignore
  answers for a previous selection.
- An unrelated account, model, asset or vocabulary update must not clear
  an unresolved error or start a drain. An eligible correction must still
  unblock matching work. Starting an event tap is not evidence that a
  credential works. Keep local model prewarming and downloads functional.
- If an authorized, newest interrupted row is held solely because a
  recorded endpoint or model differs, keep it waiting for that selection.
  Restore the matching configuration to resume it. Older interrupted
  rows, unknown destinations, cancelled and salvaged audio stay manual.
  Never expand automatic recovery permission for a provider-only row.

`ServiceMonitor` coordinates the menu, the held error and the retry queue.

- A saved key and a usable model are separate facts. A batch-only
  OpenRouter model leaves the key saved, and the menu asks for another
  model. An Azure resource works the same way.
- Every notification names the service it concerns. Model downloads and
  Parakeet vocabulary no longer post `apiKey`.
- A fix that arrives before its service is usable is owed until it is. For
  Apple Speech, clearing the error and draining wait for the answer about
  the resolved language. The first answer after launch fixes nothing.
- Switching back restores that service’s error unless a matching fix
  arrived meanwhile. Only key or credential-pair repair can resolve a
  rejected key. A model change can resolve model access. Returning to a parked
  error by itself must not start a drain. Switching to a healthy service
  still checks for its waiting recordings.
- Resuming after a restored endpoint, model or revision requires the same
  known service on the row.

**Checks.** Replay valid and batch-only pins, missing and available
languages, nil installation requests, stale readiness completions and
matching or unrelated setting changes. Assert menu state, persistent
failure and exact drain count, then recover a recent recording across a
gateway switch without sending to a different host. Include older,
provider-only and manual rows as controls. Drive the monitor,
scanner and queue together, because the app target has no tests, and check
the controller's wiring separately.

**Late replies.** A foreground auth or model failure, a foreground
transcript and a successful manual or queued retry belong to the service,
credential generation and configuration captured for that request.
Update that service's held diagnosis, even when it is offscreen. Ignore
a reply for a replaced key, resource, gateway or model. Delayed UI
delivery must not reassign the error or clear a newer one. A foreground
failure notice names the service and settings page that handled that
dictation, even after a switch. Keep request
identity in memory only. Do not retain audio, screen terms or key bytes
in the diagnosis.

Hold Gemini's auth failure until after switching to Parakeet. Parakeet
stays usable, and returning to Gemini reveals the problem. Park an
OpenAI auth failure, start a Gemini retry, switch back and let the retry
succeed. OpenAI stays in error. Repeat success and failure with a
changed key or model and a matching control. Compare the selected and
parked diagnoses and verify that a reply alone never schedules a drain.
A return to an unchanged broken service sends zero requests. A valid
repair or a switch to an unaffected service still starts one drain.
Check this distinction in the correction model and native replay.

**Failures first seen in the queue.** With no prior foreground failure,
let launch or reconnect encounter an invalid key or an unavailable model.
The actual service request owns that diagnosis and any notice. Manual
Retry must record the same evidence, including a failed second opinion
or a one-time request, without changing the row's retry permissions.
For [manual-only rows](history.md), retain the explicit Retry message and
suppress automatic queue and account banners. Launch recovery runs before
the launch drain. Its first refusal must reach the same monitor so that
the drain cannot send the recording again.
Do not present a stale repair notice after a key or configuration change.
A provider switch alone must neither transfer the diagnosis nor free the
blocked queue. An automatic trigger that was already waiting must
recheck the held diagnosis before dispatch. A successful explicit Retry
can still clear the matching diagnosis. A model change alone cannot clear
an authentication failure or schedule a drain while the key is rejected.

Replay both failures through recovery, launch, reconnect and explicit Retry.
Switch away and back with unchanged settings, and count zero additional
requests. While another provider is selected, change the model for a
service with a rejected key and confirm it stays blocked on return.
Exercise a matching key or model fix, a successful manual
attempt, unrelated changes, old replies after credential replacement
and a healthy service with waiting audio. Check the original provider
in the notice, the held and parked diagnoses, and the absence of new
automatic permission for one-time attempts. Quota, timeout and offline
results must not set an authentication or model diagnosis. A control
that reports only successful retries must fail.

## R4. Changing Advanced during a request can relabel or reroute its retries

**High.** Start a transcription with a model override. Change it while the
request is suspended. Multiple [batch engines](../../../macos/JotCore/Sources/TranscriptionClient/Engines)
look up the setting again for the retry and for the History receipt.
An Apple Speech locale can also change before recognition begins.

Hold the chosen model or locale for one foreground dictation or one
explicit or automatic retry, including language and vocabulary fallbacks.
The receipt must identify the model that served the request. The next
request picks up a changed preference. Preserve existing durable target
rules for Azure, Gemini, OpenRouter and TinyASR. Do not require old
on-device recordings to have the original language pack forever.

**Checks.** Freeze each engine's input, change the relevant setting, and
inspect the built request, a retry, returned model and next invocation.
Exercise Microsoft, OpenAI, ElevenLabs, Grok, Meta, Apple Speech, and
existing GGUF, Parakeet and TinyASR controls. A second lookup of the
setting for the first receipt must fail this test.

## Verification boundary

Enumerate the selection and readiness decisions with finite inputs.
Explore two overlapping saves with change, completion and cancellation
in all legal orders. Check that the selected endpoint and credential
generation always belong to a committed pair and the original request
identity survives a setting change. Use the same cases in native probes
and include a control that accepts an old completion. These are local
permissions and ordering guarantees under serialized app callbacks.
Actual Keychain prompts, asset delivery and power loss between writes to
different OS stores are outside the model.

For R4 the in-memory snapshot starts at DictationContext selection, before
the microphone, stream setup or speech detector can suspend. The xAI
Live URL and its receipt must use that same model. Keep these transient
choices separate from the durable Azure, Gemini, OpenRouter and TinyASR
routing fields. Only a known matching provider may automatically resume
a recent interruption after restoring its endpoint, model or revision.
