# Mac 0.4 • Interrupted delivery

## D1. A response can type or send a message after sleep or quit

**Critical.** On 0.3.5, release the key and pause a live or batch reply.
Send a sleep notification while the [coordinator](../../../macos/JotCore/Sources/SessionCoordinator/DictationCoordinator.swift)
is transcribing. Wake with a different app in front and resume the reply.
Only capture and finalization remember the sleep. The answer can be typed
into the new app. With the original app in front, automatic Return can
send it. The same risk exists during quit until the process exits.
A begin or Paste Last queued while asleep can also start fresh work.

A sleep after release ends permission to deliver this session to the
desktop, even if a wake arrives before a callback. Quit closes that
permission for the rest of the process. Reject new starts and Paste Last
throughout either interval. A wake permits a new invocation but cannot
revive the old one.

- Keep the existing capture and stop guarantees. Finalize once, defer
  interrupted recordings until wake, and leave a recording for launch on
  quit. Do not start a deferred batch upload from a failed live finish or
  queued task while sleeping or quitting. A wake that precedes the failed
  finish can release that recording for History only.
- An already running request can finish. Save a usable answer in History
  with its original and cleaned words, model and partial flag. Keep the
  recording if incomplete or unsaved. Give an interrupted delivery receipt,
  with no fresh clipboard copy, insert, Return, learning observation or
  promotion to Paste Last. No second request for a successful answer. A
  failed request retains its genuine retry disposition. Esc, a deleted
  recording and an obsolete callback must never recreate a session.
- The guarantee starts when the owner processes the interruption. System
  events already delivered and requests already dispatched cannot be
  recalled. Do not make shutdown wait on the network.

## D2. A pending fallback or Return can outlive its destination

**High.** Suspend the [insertion ladder](../../../macos/JotCore/Sources/InsertionEngine/InsertionCoordinator.swift)
while checking an Accessibility write. Move the cursor to another field of
the same process before returning success. The existing Return check first
samples the field *after* that wait. It can submit the other field. A
cancelled submit delay also continues, and a delayed fallback can still
copy or paste across sleep.

For each delivery, check that it is still authorized before starting any
further desktop action. On sleep or quit invalidate a pending manual paste
too. Preserve a completed write and always balance a posted key down with
its key up. Restore only a clipboard revision still owned by this paste.
Stop a delayed fallback or Return if the observed target changed during
the wait, or secure input became active. Recheck the Return preference
before posting. Retain the current product behavior of choosing the front
app when insertion starts, including launcher panels, and of allowing
ordinary insertion in apps without readable field identity. Do not send
Return on a known lost or changed field, an unverified paste, missing
words or a manual paste. A clipboard read identifies no particular app.

## Required evidence

1. Gate the actual coordinator at live finish, batch response and
   insertion. Cross sleep, repeated wake and quit with successful, partial
   and failed replies. Check requests, records after reopening, audio,
   previous Paste Last, observations and desktop actions. Include normal
   dictation, cancellation and another successful press after wake.
2. Run the real insertion ladder against controlled Accessibility, a
   private clipboard and key spies. Interleave revocation with read-back,
   a promised read, paste failure and the submit delay. Cross same, changed
   and unavailable fields with secure input and preference changes. Drive
   the order with continuations or callbacks. No global input or real
   sleep is required.
3. Extend the [lifecycle proofs](../../../verification/lifecycle/README.md)
   beyond stop. Show that arbitrary wakes cannot restore permission for an
   interrupted request and that the next irreversible step requires a
   current grant. Bind the modeled decisions to Swift examples. Removing
   the interruption latch or checking only after the field switch must
   produce failing controls.

The model assumes serialized owner decisions and separates an observed
field change from changes macOS never reports. It does not assert which
process consumed an already posted event or read a clipboard promise.

## Decisions from review

- A reply in flight keeps the single coordinator busy until it finishes
  or is cancelled. Wake cannot detach it. A never-started request and a
  failed Live finish both check for interruption before starting batch
  work. On quit leave recorded audio for launch. On sleep park it once,
  then release to History on wake, even if wake came first. Suppress stale
  previews. Delay automatic drains during sleep, resume pending triggers
  at wake and permanently close admission at quit. Never re-send a row
  just because a wake occurred during another row's request.
- An interrupted answer uses the existing transcript-ready and
  interrupted-delivery events. Before updating the index or inserting,
  distinguish a deleted folder from a refused write in an existing one.
  A deletion cannot create a ghost row. A refused write uses the
  [indexed recovery path](history.md). Do not promote the answer to
  Paste Last. An insert that already landed keeps its receipt, without
  further Return or learning. Cover sleep between task creation and
  dispatch, during live finish and detector checks, and after the
  desktop write. Include deleted folders on success and failure.
- Sample the app and focused field before the first write. A known
  field becoming unavailable revokes fallback and submission. A field
  that was never readable keeps the normal paste behavior. Wake a
  cancelled clipboard waiter, stop polling for an Accessibility update,
  and cancel a pending Return delay. Both failed posts and unread
  promises require a live grant and the same safe target for any new
  copy. On refusal, restore the original clipboard immediately while
  this paste owns it. A restore requires the exact marker bytes and
  revision. Check that an older operation cannot restore over a newer paste.

This intentionally changes one old fallback expectation. A switch before
insertion begins still chooses the new app. Once an Accessibility attempt
starts, losing that app or its known field interrupts delivery. The text
remains in History. Do not retry the same write in a second destination.

The success count belongs to the answer that was inserted, including
line breaks and tabs, even if an interrupted session cannot become Paste
Last. A reply cannot overwrite a replaced folder, newer schema or unknown
JSON layout. If B was delivered then deleted during insertion, clear Paste
Last instead of exposing A. If sleep prevented B from being delivered,
A remains the last legitimate delivery. Exercise both cases with a
previously delivered A. Gate manual Paste Last separately at read-back and at a
promised read. A cancelled wait cannot claim insertion based on a foreign
copy. Model immediate restoration after a refusal and exercise a marker
change with the same revision, a revision change with the same marker and
a retained owner. Omitting either check or omitting restoration must
fail. Verify that cancellation does not mark a slow field as unreliable.
Native event delivery and key-pair timing are outside the model.
