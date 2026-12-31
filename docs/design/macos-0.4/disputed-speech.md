# Mac 0.4 • Conflicting speech evidence

## S2. A plausible live answer is followed by local silence

**High impact, uncertain frequency.** In 0.3.5, return plausible words
from Live and report a complete negative scan of the same recording.
[The coordinator](../../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
deletes the folder as if there were no contrary evidence. The
[delivery proof](../../../verification/dictation/Delivery.lean) correctly
requires that silence cannot type text. It makes no claim about keeping
the recording. The older [F9b](../product-reliability.md) describes a
playable record, while the implementation discards it.

**Decision.** Preserve this disputed audio for manual Retry. Do not
insert, auto-submit, put on the clipboard, save unverified words as a
transcript, teach the Dictionary or start another request. Retain the
existing silent terminal event, use a visible manual-only History row
and explain that the recording is saved. An unsuccessful Retry must
not turn it into automatic work. An explicit successful Retry may
replace the row and allow ordinary retention. Protect against a refused
metadata write using the recovery permit. Keep short accidental taps,
ordinary silent recordings without competing evidence, a disabled
detector and cancelled attempts on their existing independent paths.

**Checks.** With a scripted microphone and reconciled live result, cross
positive, negative and undecided detector answers with Never Keep and
Forever. Reopen, reindex and run every drain. A disputed answer leaves
exactly one playable row, zero new requests and no cursor output.
Retry offline, relaunch, then explicitly retry successfully. There must
be no background send between the two actions. Include cancellation
during the detector wait, a refused write, and an ordinary silent batch
control. Extend the formal check from the terminal event to the storage
decision. A model that silently discards the disputed recording or admits
a background send after Retry must yield a counterexample.

The checks model disagreement between two components. They do not measure
the accuracy of a real detector or identify which answer was correct.

Use the existing failed History status and manual-only no_speech code
under [H1](history.md), plus a distinct silent outcome explanation in the
pill. This narrows [S1](speech.md) only for conflicting live evidence.
The refused-write check assumes that revoking the pre-created permit
still succeeds. Neither mechanism can protect a file system that refuses
both writes.
