# Mac 0.4 • Microsoft destination ownership

## A1. Changing the Azure resource can redirect waiting audio

**Critical.** In 0.3.5, queue a Microsoft dictation for resource A
offline. Select resource B and its key and reconnect.
[DictationContext](../../../macos/JotCore/Sources/SessionCoordinator/Services.swift)
does not remember an Azure resource. [SessionMeta](../../../macos/JotCore/Sources/HistoryStore/SessionMeta.swift)
admits a Microsoft request to either resource. The same switch during
recording, a failed stream or a transient retry changes the upload
destination. [Live setup](../../../macos/JotCore/Sources/TranscriptionClient/Engines/ProviderServices.swift)
can combine a previous host with a newly read key.

### Required behavior

- Take the resource name and credential generation together at selection.
  Apply the choice through live setup, each frame, fallback, encoding,
  retry and second chance. A change to another provider alone does not
  retarget an active session. Refuse an invalid resource or unavailable key
  before sending. Recheck the resource and key generation on both sides
  of reading the key. An already authorized send cannot be recalled.
- Trim the resource name, then uppercase it only if it is entirely ASCII.
  For new Microsoft sessions store only the base64 SHA-256 digest of
  the resulting UTF-8 bytes, as [Windows](../../../windows/src/WhisperJot.Core/Transcription/TranscriptionSelection.cs)
  does. Never persist the key, its generation, the resource or URL in
  History, or add any of them to logging. Keep the existing Gemini digest.
- An automatic retry, key change, launch or recovery must respect the
  recorded resource. A restored matching resource with a usable key can
  resume eligible work. Show that a mismatched row is waiting for its
  original selection. Keep the documented provider-only behavior for older
  rows without a digest. A manual Retry selects its resource at the
  click. Failure cannot authorize future sends there. Success adopts
  the new destination. Preserve the [manual-only rules](history.md).
- Limit Live to the selected host through the WebSocket handshake.
  No redirect can carry an Azure credential or audio to another host.
  Keep the existing Gemini gateway and same-origin rules and the
  documented Microsoft wire protocol.

### Required evidence

1. Exercise normal, case-equivalent, changed, missing and restored
   resources with fake credentials. Change the key during lookup, or
   change the resource during encoding, live setup and an automatic
   resend. Inspect the actual authorized request, host and headers
   through an intercepted endpoint. Check live revocation and redirects.
2. Run a whole dictation into an isolated folder and History store.
   Reopen it and try drain, recovery, failed and successful manual Retry
   across resource changes. Inspect metadata and count sends. Include
   legacy, unrelated provider and invalid-resource controls.
3. Check all finite combinations of resource equality, credential epoch,
   selection time, automatic or manual admission and outcome against
   matching Swift cases. The negative control that checks only the
   provider must reproduce the cross-resource upload. Pin the digest
   and target matching with a shared fixture read by both platforms.

These checks observe local authorization and scripted requests. Azure
deployment configuration, service availability, TLS and packets already
submitted to the operating system are outside the model.

### Decisions from review

Always compute the resource digest, including for empty or invalid
values, to match the Windows rule. Validity is a separate dispatch
requirement. On both platforms trim surrounding whitespace first. When
every character is ASCII, uppercase the name. If any non-ASCII character
remains, hash the full trimmed string unchanged. A malformed preference
must never become a valid host through Unicode expansion. Test ß against
SS, mixed ASCII and non-ASCII names, and a one-to-one mapping such as é.
Pass the original selection to delayed Live setup and
refuse all Microsoft redirects. Check authorization before encoding and
around credential lookup. Never forward a socket error containing a
resource URL or an upstream response echo. Use local guidance instead.

If authorization changes during an automatic attempt, keep the pending
row eligible for the original selection. A recent interrupted row with
a different recorded endpoint follows the existing model-wait rule.
Recheck this during encoding, between live failure and batch, at restart
and after restoring the old resource. The original endpoint must be
identifiable as the reason for waiting on retryable failures too.
