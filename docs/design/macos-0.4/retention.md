# Mac 0.4 audio retention

## H6. A temporary upload can outlive Never Keep

[AudioUpload.flac](../../../macos/JotCore/Sources/TranscriptionClient/Engines/EngineHTTP.swift)
writes `audio.<UUID>.flac` beside the master. Gemini, Microsoft, ElevenLabs,
OpenAI, Grok and OpenRouter use this path. A process exit between writing
and removal, or a refused removal, leaves a second copy.
[RetentionPolicy](../../../macos/JotCore/Sources/HistoryStore/RetentionPolicy.swift)
only checks `audio.caf` and `audio.flac`. Recovery can therefore save a
complete transcript and purge the master while retaining the upload
indefinitely. The sweep also counts failed removals as successes.

There is a second gap in [startHistoryServices](../../../macos/App/Sources/DictationController.swift).
When SQLite cannot open, the early return prevents the immediate purge
callback and the launch sweep from running even if the complete transcript
reaches its file.

**Acceptance.** Keep the [existing retention rules](../../PRIVACY.md)
for the master. Immediate cleanup after a durable answer must work
independently of SQLite availability. Both immediate cleanup and an
eligible age-based sweep must cover the master, legacy upload and orphaned
UUID uploads in that session. Never Keep protects partial or unsaved
dictations. Keep Forever and unexpired recordings keep their masters.
Exactly one day old still counts as unexpired for a one-day setting.
After exclusive startup, remove orphaned uploads under every setting
when the master has readable samples through its declared length.
Without one, protect any surviving audio until the recording would
otherwise be eligible for deletion. Run this
pass even when the index cannot open. Also finish [interrupted
discards](history.md) outside the recordings directory and in marked
session folders when no recovery scanner can run.

Clean up each upload on return or error. Recognize owned files by the
exact names the app generates. Exclude active encodes, lookalikes,
directories, links and unrelated files. Do not follow a link at the
cleanup directory itself. A later launch must recognize old 0.3.5
uploads as well as new ones. Mark new temporary names with
the current process run ID so cleanup cannot race an encoder. If the
encoder cannot remove its own file, the next run can reclaim it.
Log failed removals without content, exclude them from success counts
and try them again on a later pass. Recognize uploads only inside the
session being checked.

**Checks.** Return the actual count of files removed. Exercise immediate
cleanup through a Core callback that accepts an optional index. In an
isolated session transcode synthetic speech to a UUID-named FLAC,
verify the decoded samples and leave it behind at
simulated exit. Run recovery, immediate cleanup and a second sweep. Test
two orphan files, a legacy upload, a live encode, an unrelated FLAC, an
invalid UUID, a directory and a link to a sentinel. Use a failed removal
then restored permissions, and replay the app callback without a store.
Exercise Never Keep, Forever and a one-day setting just before, at and
after expiry with complete, partial and missing words. Recheck the
[retention model](../../../verification/reliability/Retention.lean)
for eligibility and prove that only eligible, owned, inactive files can
be counted as removed after a successful operation. Ignoring UUID uploads
or counting refusals must fail a control.

These checks cover app-managed files visible after a process exit.
They assume a stable directory during a removal and a single app owner.
They do not establish secure erasure on storage media, in backups or in
filesystem snapshots.
