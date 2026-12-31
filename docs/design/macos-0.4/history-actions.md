# Mac 0.4 History actions during Retry

The [History pane](../../../macos/App/Sources/Windows/HistoryWindow.swift)
waits 250 ms after the last change notification before refreshing. A
successful Retry can therefore change the file and index while the screen
still shows the old row. Keep the debounce. Check the user’s selection
against the current recording at the point of mutation.

## H4. Discard All can delete a newly recovered transcript

Open Discard All with failed recordings A and B. Let a Retry return words
for A. Confirm before the next refresh. The pane still lists A and B,
and [delete by ID](../../../macos/JotCore/Sources/HistoryStore/HistoryStore.swift)
removes both folders. The dialog also stores only a Boolean, so it has no
fixed selection to exclude a new failure C if the list refreshes.

**Acceptance.** Freeze the matching attention rows and count when the
dialog opens, including collapsed rows within the current search. Attach
the dialog to the pane so the last attention row can leave the list.
Core owns the attention rule. Any raw or cleaned transcript in either the
index or file excludes a recording, even after salvage. For each confirmed
row use one database write to check the file and index, move the folder
and remove the row. Require the same UUID, canonical folder, status,
error code, message and duration. Retry counters alone do not change
the displayed selection. Skip active or in-flight sessions and missing,
unreadable, corrupt or future metadata. Leave new arrivals alone. Refresh
and explain changed or skipped rows separately from failed removals.
Cancel drops the selection. Keep the existing single-row Delete and
Privacy settings’ Delete All History separate.

**Checks.** Freeze A and B, recover A, add C and confirm both before and
after a simulated refresh. Only B may disappear. Repeat with A changed
but still needing attention, moved to a different folder, deleted or
unreadable. Cover the last row recovering, either store holding the only
words, malformed or newer files, unchanged, filtered, cancelled and move-refusal
controls. Verify files, SQLite and a rebuild. Model deletion as a subset
of both the confirmed selection and the live eligible rows. Dropping
either check must admit a counterexample.

## H5. Saving a stale Fix can silently replace a new answer

Start Fix on “meet Monday” and edit the name. Let Retry add “at noon”.
Save before the pane refreshes. The sheet has yet to display its warning.
The [save callback](../../../macos/App/Sources/DictationController.swift)
uses the original text only for learning. The store writes the draft over
the newer cleaned transcript and the sheet reports success.

**Acceptance.** Compare the version the editor has shown with the current
file and index in one database write. Check identity, canonical folder,
raw and displayed words and correction revision, including
[index-only answers](history.md). Return a saved version, a conflict
with the current version, or a read or write failure. If it
changed, retain the draft and show the latest text with an inline choice
to start from it or explicitly keep the draft. Recheck that exact version
on replacement. A second change requires another decision. Changing
identity, losing access or refusing a write must never confirm a save or
teach the Dictionary. A successful save updates the next edit immediately
and learns only the user’s corrections against the draft’s original base.
An earlier in-flight Retry must still respect that save. Both a delayed
refresh and a conflict reveal the latest text. Starting over resets
the base. Keeping the draft rechecks the exact replacement. A draft equal
to the latest stored answer needs neither another write nor learning.
Recheck the file even when the displayed answer already equals the
draft because a second replacement can precede the next refresh.
If the draft still equals the original but Retry changed the answer,
**Keep my draft** restores those original words over the new answer.
Preserve the new raw transcript and skip learning for this restoration.
The local saved version advances immediately so its delayed refresh cannot
erase a second edit.

The 0.4 offscreen review found that the default Done button remained
available during a conflict. Clicking it dismissed the unsaved draft.
While editing, identify the draft and the new saved version separately.
Keep Cancel explicit. Hide Done and Delete and block interactive sheet
dismissal until the user saves or cancels. Cancel must leave the saved
version untouched. Keep Retry and playback independent of this decision.
Confirm the control visibility and compare the two texts in both light
and dark appearances. Closing the entire app and deleting a recording
outside the sheet remain separate actions.

Programmatic navigation can remove the History pane that owns a draft.
For every request through `MainWindowController.show(section:)` from the
menu, keyboard, status item, notices or URL commands, bring the window
forward but preserve its current section while any sheet is attached.
This includes read-only details and confirmation sheets. Verify History,
Settings, Dictionary and About requests both with a sheet and after
dismissal. Discard blocked requests so closing the sheet cannot cause
a surprise change of pane.

**Checks.** Gate Retry around Save, with and without a pane refresh.
Exercise two successive replacements, explicit override, starting over,
immediate second edits, a raw-only change, an unedited draft kept over
a changed answer, a draft equal to the latest answer, deletion,
unreadable metadata and refused writes.
Check the draft, raw and cleaned words, learning count and rebuilt row.
Check the dismissal and button guards before editing, during a conflict
and after a failed save, a successful save or cancellation. Compare both
versions in one sheet with short and long text in both appearances.
Extend the [compiled sheet replay](../../../verification/deletion/mac.py)
and [correction model](../../../verification/reliability/Correction.lean).
Prove that a successful write requires a matching displayed or confirmed
version and that a rejected save leaves the draft and learning unchanged.
Ignoring the second replacement must fail a control.

These schedules use a temporary store, a scripted request and explicit
refresh events. They cover one editor, two replacements and a three-row
selection history. They do not measure real SwiftUI delivery latency.
