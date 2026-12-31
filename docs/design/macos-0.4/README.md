# WhisperJot 0.4.0 for Mac

The review started at `be40869`, tagged `v0.3.5`. The previous public
Mac installer was 0.3.0. This list describes user-visible failure modes
and the checks that guard against them. Priority reflects the possible
consequence. The tests do not estimate how often a failure occurs.

## Findings and acceptance criteria

| ID | Priority | What users could experience | Required outcome |
| --- | --- | --- | --- |
| [D1](delivery.md) | Critical | A late answer could land in another app after sleep or quit. | Preserve the answer in History, suspend new requests and revoke desktop delivery. |
| [D2](delivery.md) | High | A delayed paste or Return could follow a field change or cancellation. | Recheck the target before each action and restore only the original owned clipboard. |
| [H1](history.md) | Critical | A failed manual retry could authorize a later cloud upload. | Keep one-time requests manual, including after relaunch. |
| [H2](history.md) | Critical | Reindexing could erase the only cached words and send the recording again. | Repair the matching folder from SQLite without losing edits or incomplete recordings. |
| [H3](history.md) | High | A discarded clip could be recovered as if it were an interrupted dictation. | Secure the discard before announcing it and retry unfinished cleanup. |
| [H4](history-actions.md) | High | Discard All could remove a newly recovered answer. | Revalidate the exact selection before removal. |
| [H5](history-actions.md) | High | Saving a draft could silently overwrite a new Retry answer. | Show the conflict and honor only the version the user confirmed. |
| [H6](retention.md) | High | Temporary upload audio could outlive Never Keep. | Remove abandoned copies, preserve active encodes and protect the only recoverable recording. |
| [A1](azure.md) | Critical | Microsoft audio could follow a change of Azure resource. | Bind Live, batch and recovery to the selected host, retaining only a digest in History. |
| [U1](uploads.md) | High | An adapter could send audio after the service key was removed. | Require valid authorization before each dispatch. |
| [U2](uploads.md) | High | Errors could store private hints or trigger repeated invalid uploads. | Present local guidance and stop both retry paths for media refusals. |
| [R1](selection.md) | High | Setup could say no service was selected while recording for Gemini. | Require a choice and preserve upgrades with legacy keys. |
| [R2](selection.md) | High | Checking a rejected key could replace the working Azure resource. | Validate and announce the key and resource together. |
| [R3](selection.md) | High | An unrelated result could clear the wrong service warning or start a retry. | Require a matching correction and current service readiness. |
| [R4](selection.md) | High | Changing a model during a request could change the retry or its History label. | Keep the request's original model or locale. |
| [V1](vocabulary.md) | High | Labelled credentials in a screen excerpt could become hints. | Filter common assignment, header and structured-value forms before ranking words. |
| [V2](vocabulary.md) | Medium | Two observations of one insertion could teach a spelling twice. | Credit an evidence key once per insertion. |
| [S1](speech.md) | High | A cold detector could hang forever, or a bad scan could count as silence. | Bound the wait and treat an unreliable scan as undecided. |
| [S2](disputed-speech.md) | High | Live words contradicted by the detector could disappear with the recording. | Keep just the recording for manual Retry and never insert the disputed words. |
| [C1](capture.md) | High | A microphone restart before the first sample could hide a missing opening. | Warn and suppress Return when the user had already been cued to speak. |
| [L1](window-coverage.md) | High | Parakeet could return incomplete text after skipping part of a recording. | Require every decoder window and fall back to the full recording on failure. |
| [L2](local-decoding.md) | High, conditional | A long queued native decode could exhaust a new dictation's deadline. | Give foreground work priority while preserving the interrupted request and its budget. |
| [L3](offline.md) | High | A broken local installation could start an unsolicited download. | Validate before local loading and leave downloads to an explicit action. |
| [K1](shortcuts.md) | High | A late shortcut worker could record with no Stop control. | Admit one generation and limit repeated startup attempts. |
| [K2](shortcuts.md) | High | A stale key-down could swallow the next press after restart. | Retire old input and timers while preserving the selected binding. |
| [K3](shortcuts.md) | High | History and recovery notices could be invisible before the shortcut started. | Show the notice without starting a shortcut or exposing an idle control. |
| [K4](shortcuts.md) | Medium | Limited typing access could hide an unresolved service error. | Prioritize the error while keeping the access action. |
| [M1](setup.md) | High | A completed sound check could continue blocking dictation. | Release the mic when its graph closes and preserve the result. |
| [M2](setup.md) | High | A permission granted outside the wizard could leave practice unusable. | Reconcile late grants on eligible screens without repeated prompts. |
| [P1](practice.md) | High | Try It could miss a same-second dictation or pick an unrelated result. | Match the current session ID, receipt and field contents. |

## How the release was checked

Neon, Opus and Codex independently inspected the Mac source. Neon reviewed
each spec before implementation. The reviews led to additional checks for
cancelled clipboard promises, partial reads, credential changes during
dispatch, preserved drafts and unclaimed model files. The [verification
map](../../../verification/SCOPE.md) distinguishes executable evidence
from platform assumptions. The suites use temporary stores, scripted
microphones, local request interceptors and controlled callbacks.
Additional tests on an Apple silicon Mac with macOS 27.3.1 and Xcode
27.3 used synthesized speech, the installed Parakeet v3 model and
isolated TinyASR, SenseVoice, Silero, CTC and Parakeet Ultra models.
No personal recordings were used.

A token-stream subscription changed one word boundary in 66 speech
samples. The final [window check](window-coverage.md) kept the original
decoder behavior in all 66 comparisons. A missed window still falls back.
The [original finding](local-decoding.md) explains why delivery byte
counts alone were insufficient. The suspected invisible-panel click
block did not reproduce in the [AppKit probe](setup.md#hidden-panel-check).

TinyASR returned the four expected phrases in two ten-minute runs.
SenseVoice Small on Metal recognized the short command and marked the
result of a timed-out 601-second clip as partial. On 45 seconds of
repeated speech it missed words. Both the short and repeated recordings
produced the same text on 0.3.5. These comparisons check regressions on
specific clips. They cannot establish general recognition accuracy.

With IP network connections blocked, Silero recognized speech, silence,
silence and speech in sequence. Parakeet v3 and Ultra each recognized
the expected sentence both with and without CTC word spotting. The
[offline probe](../../../verification/runtime/README.md#checking-prepared-models)
lists the model revisions and how to repeat the checks. Apple Speech also
recognized the sentence with and without vocabulary hints using the
requested English language on this Mac.

The [History checks](history-actions.md) include a light and dark
offscreen review of short and long edits. A real SwiftUI sheet dismissed
when a menu command replaced its parent pane. The window now stays on
that pane until the sheet closes.

## Limits

**Live Gemini transcription was not verified for 0.4.0.** The default
model remains `gemini-transcribe-1`. The tests use scripted responses
for cloud services. This release has no result for a physical microphone
or Bluetooth route change, a real permission prompt, VoiceOver, or an
interactive install on a clean account or over a running app.

Formal checks apply to their models. They cannot establish that every
hardware route, permission change, remote service or macOS scheduling
decision matches the simulation. The tests cannot withdraw a posted
keystroke or an upload already handed to the operating system. Recovery
requires some durable storage to remain writable. The optional screen
filter cannot recognize every unlabelled secret. Keep it off for windows
with sensitive material. Long native calls that ignore cancellation can
still keep a model busy. See [release procedures](../../RELEASING.md) for
signing, distribution and device checks.
