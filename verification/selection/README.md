# Choosing and correcting a service

Checks R1–R3 of the [selection spec](../../docs/design/macos-0.4/selection.md).

| Rule | Lean | Native tests |
| --- | --- | --- |
| Nothing is recorded or sent until a service is chosen. | `Selection.lean` | `ServiceSelectionTests` |
| Only a fix for the chosen, usable service clears its error and drains, once. | `Corrections.lean` | `ServiceMonitorTests` |
| A key and its Azure resource change together or not at all, and a later choice wins. | `Saves.lean` | `CredentialSaveTests` |

```bash
python3 -m verification.selection.check_lean /tmp/selection.json
JOT_SELECTION_CASES=/tmp/selection.json ./macos/scripts/test.sh \
    --filter 'ServiceSelectionTests|ServiceMonitorTests|CredentialSaveTests'
python3 -m verification.selection.wiring
```

`cases.py` states the expected results without looking at the Lean or Swift
code. It writes 960 traces of two overlapping saves: every legal order of two
starts, two answers and one other change, with the four reply pairs and nine
draft shapes rotating through them. It also writes every single correction
from every starting state, and a sample of three-step ones. Swift replays all
of them. Lean reduces all the saves and a sample of the corrections.
All 144 combinations of two selected and answering services, three
initial and incoming diagnoses, two credential generations and two
configurations run in both Lean and Swift. Without `JOT_SELECTION_CASES`
the generated replays are skipped.

A service switch preserves its parked error. Returning to a broken
service without a fix cannot authorize a drain. Returning to a healthy
one can. The native tests hold a foreground request and both kinds of
Retry across switches, verify the original provider reaches the receipt
and use a real temporary History store to count requests before and
after a repair. Key generations come from scripted values and an
in-memory replacement. No fixture reads or writes real key bytes.

**First refusal during recovery or Retry.** The newest interrupted
recording can discover an authentication or model failure before the
launch drain. The replay starts with no foreground error and counts
one request through both stages. A queued trigger checks the held
diagnosis again. A model change cannot resume an authentication failure.
An explicit Retry still works and clears the matching problem on success.
The native cases also cross recovery, automatic and manual Retry with
two refusal types and three changes while the answer is held. A one-time
failure keeps its original row and shows no automatic queue notice.
The [HUD replay](../hud/README.md) checks the answering provider's name
and rejects stale repair advice after a key replacement or a later
successful transcription with the same configuration.

`wiring.py` reads the app target, which has no tests. It checks that the
coordinator, scanner, queue, Retry, menu and both windows use the tested code.

**Controls.** The picker default permits a fresh install to send. An old
completion that isn't checked overwrites a later choice. Storing the resource
on a focus change leaves half a pair after a rejection. Letting any saved key
clear the error hides one that still holds. Removing `currentProvider` from
any one component fails the wiring check. The wiring also rejects dropping
either service-result callback or reading the bound provider after
asynchronous HUD delivery.

**Outside the model.** Keychain dialogs, asset downloads, SwiftUI focus, and
power loss between the Keychain and preferences writes. The guarantees assume
callbacks run one at a time on the main actor.
