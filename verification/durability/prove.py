"""Recording and transcript recovery after process exit or a refused write.

Offsets identify source bytes, even if sample values happen to be equal.
The model separates application buffering from OS-visible bytes. It does
not assume that the page cache survives loss of power.
"""

from z3 import And, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import minimum, verify


def exit_boundary():
    done, step, held, header, index = Ints("prior packet buffered header index")
    whole = And(done >= 0, step > 0, header >= 0, 0 <= held, held <= step * 2)
    sent = done + step
    length = header + 2 * sent - held
    recovered = (length - header) / 2
    verify("an OS-visible whole write covers every forwarded frame", And(whole, held == 0),
           recovered == sent)
    verify("pending user-space bytes give an exact process-exit deficit",
           whole, sent - recovered == (held + 1) / 2)
    verify("each complete forwarded sample ends within the recovered payload",
           And(whole, held == 0, 0 <= index, index < sent),
           And(header <= header + 2 * index, header + 2 * index + 1 < length))
    verify("assuming buffered appends survive a process exit loses a frame",
           And(whole, held > 0), recovered == sent, negative=True)


def partial_write():
    old, packet, cut, tail, i = Ints("written refused prefix_bytes tail suffix_byte")
    allowed = And(old >= 0, packet > 0, tail > 0, cut >= 0, cut < 2 * packet)
    # Without rollback a throwing append is uncounted. Subsequent samples
    # follow whatever bytes the stream retained.
    sent = old + tail
    stored = 2 * old + cut + 2 * tail
    verify("the uncounted byte total equals the failed prefix length", allowed, stored - 2 * sent == cut)
    verify("the batch encoder sees precisely the extra complete frames", allowed, stored / 2 == sent + cut / 2)
    verify("a one-byte prefix can corrupt alignment without changing the count",
           And(allowed, cut == 1), And(stored / 2 == sent, (2 * old + cut) % 2 == 1))
    position = And(allowed, i >= 0, i < 2 * tail)
    disk_index = 2 * old + cut + i
    sink_index = 2 * old + i
    verify("each later byte has the original lane exactly for even cuts",
           position, (disk_index % 2 == sink_index % 2) == (cut % 2 == 0))
    verify("a retained prefix displaces every following sample",
           position, (disk_index == sink_index) == (cut == 0))
    verify("the dropped final byte of an odd file comes from the successful tail",
           And(allowed, cut % 2 == 1), And(stored - 1 >= 2 * old + cut, stored - 1 == 2 * (stored / 2)))
    verify("rounding the reported frame count cannot prove lane alignment",
           And(allowed, stored / 2 == sent), cut % 2 == 0, negative=True)
    restored = 2 * old
    verify("rollback restores the file length and every suffix byte's position", position,
           And(restored + 2 * tail == 2 * sent, restored + i == sink_index))
    verify("leaving the failed prefix in place changes the suffix position",
           position, disk_index == sink_index, negative=True)


def read_loop():
    frames, cursor, got, limit = Ints("frames cursor received capacity")
    step = And(0 <= cursor, cursor < frames, limit > 0, got > 0, got <= minimum(frames - cursor, limit))
    verify("a nonempty partial read advances without overshoot", step, And(cursor < cursor + got, cursor + got <= frames))
    verify("each nonempty read decreases remaining work", step, frames - (cursor + got) < frames - cursor)
    verify("skipping to the requested count can lose a short read's suffix",
           step, cursor + minimum(frames - cursor, limit) == cursor + got, negative=True)


def correction():
    # A revision identifies an accepted correction, even an edit back to
    # the original spelling. -1 = no file transcript, 0 = original words.
    disk, revision = Ints("disk_revision last_accepted")
    file_partial, row_partial, written = Bools("file_partial row_partial write_ok")
    # Only a file containing an answer can already have a partial marker.
    # A displayed row can predate the authoritative file.
    same_session = And(disk >= -1, revision >= 0, Implies(file_partial, disk >= 0),
                       revision == If(disk < 0, 0, disk))
    partial = If(disk < 0, row_partial, file_partial)
    saved_flag = Or(file_partial, And(disk < 0, row_partial))
    next_revision = If(written, revision + 1, revision)
    saved = If(written, revision + 1, disk)
    verify("an accepted correction carries the source transcript's partial flag",
           And(same_session, written), saved_flag == partial)
    verify("a refused edit cannot replace the last accepted revision",
           And(same_session, Not(written)), And(saved == disk, next_revision == revision))
    verify("the edit invariant survives another accepted or refused write",
           same_session, And(saved >= -1, next_revision == If(saved < 0, 0, saved),
                             Implies(If(written, saved_flag, file_partial), saved >= 0)))
    verify("copying only the raw words can make a partial purgeable",
           And(same_session, written, disk == -1, row_partial), file_partial == partial, negative=True)
    verify("taking the flag from a stale row can erase a newer partial",
           And(same_session, written, disk >= 0, file_partial), row_partial == partial, negative=True)

    # Insertion resumes from the latest file, falling back to the original
    # answer only if that file still lacks words. A refused receipt leaves
    # the existing file intact. No other edit interleaves with the write.
    receipt = If(written, If(disk >= 0, disk, 0), disk)
    verify("receipt preserves every committed edit across a process exit",
           And(same_session, revision > 0), receipt == revision)
    verify("an unconditional original receipt overwrites a correction",
           And(same_session, revision > 0, written), If(written, 0, disk) == revision, negative=True)


def delivery_cuts():
    # Place a process exit anywhere in the foreground write sequence.
    # Time is an arbitrary ordered integer, including ties with a commit
    # (the commit is then visible). A refusal still publishes to SQLite.
    write, index, purge, edit, receipt, final_purge, exit_at = Ints(
        "write index purge edit receipt final_purge exit_at")
    first_ok, fixed, final_ok, partial, never = Bools("first_ok fixed final_ok partial never")
    order = And(write < index, index < purge, purge < edit, edit < receipt, receipt < final_purge)
    first = And(write <= exit_at, first_ok)
    correction = And(edit <= exit_at, fixed)
    last = And(receipt <= exit_at, final_ok)
    # Corrections and receipts retain the original completeness flag.
    durable = Or(first, correction, last)
    purged = And(never, Not(partial), Or(And(purge <= exit_at, first_ok),
                                        And(final_purge <= exit_at, Or(first_ok, fixed, final_ok))))
    verify("each foreground cut leaves complete words or recoverable audio",
           order, Or(Not(purged), And(durable, Not(partial))))
    verify("a refused first write keeps audio until the next successful save",
           And(order, Not(first_ok), Not(correction), Not(last)), Not(purged))
    verify("with Never selected, a complete saved answer permits audio removal by the final callback",
           And(order, durable, never, Not(partial), final_purge <= exit_at), purged)
    verify("using SQLite alone to authorize purge loses unsaved words",
           And(order, never, Not(partial), purge <= exit_at, exit_at < edit),
           Implies(index <= exit_at, durable), negative=True)


def relaunch():
    # One session. An interruption may have words despite a 'recorded'
    # status. File words win. An empty file may be repaired only from
    # an index entry for that exact ID and folder.
    disk, index = Ints("file_words index_words")
    exists, audio, partial, never, pending, matches = Bools(
        "exists audio partial never interrupted same_provider")
    legal = And(disk >= -1, index >= -1, Implies(Not(exists), And(disk == -1, Not(audio))),
                Implies(And(exists, Or(disk < 0, partial)), audio))
    same_id, same_folder, writable = Bools("same_id same_folder writable")
    repair = And(exists, pending, disk < 0, index >= 0, same_id, same_folder)
    words = If(exists, If(repair, index, disk), -1)
    interrupted = And(exists, pending)
    send = And(interrupted, words < 0, audio, matches)
    # Assume a successful recovery request and persistence. A partial
    # recovery reply has the same retention constraint as a live partial.
    after = If(send, 0, words)
    durable = If(And(repair, Not(writable)), disk, after)
    purge = And(interrupted, durable >= 0, never, Not(partial))
    remains = And(audio, Not(purge))
    verify("no automatic request for a durable transcript, deletion or a service change",
           And(legal, Or(disk >= 0, Not(exists), Not(matches))), Not(send))
    verify("reindex and recovery preserve any file revision despite a stale index",
           And(legal, disk >= 0, index != disk), after == disk)
    verify("an index-only answer cannot be automatically requested again",
           And(legal, repair), And(Not(send), after == index))
    verify("repair checks the identity of both the folder and the session",
           And(legal, disk < 0, Or(Not(same_id), Not(same_folder))), words == -1)
    verify("a refused repair keeps the indexed words and the recording",
           And(legal, repair, Not(writable)), And(after == index, remains, durable == -1))
    second = If(durable >= 0, durable, If(repair, after, -1))
    verify("a second reconciliation preserves the original indexed answer",
           And(legal, repair), second == index)
    verify("a blind file-to-index replacement can resend an indexed transcript",
           And(legal, repair, matches, audio), Not(And(interrupted, disk < 0)), negative=True)
    verify("every surviving session has audio or complete words after recovery",
           And(legal, exists), Or(remains, And(after >= 0, Not(partial))))
    verify("a switched service leaves interrupted audio available for manual retry",
           And(legal, interrupted, words < 0, Not(matches)), And(remains, after < 0))
    verify("using a stale index can resend a saved transcript",
           And(legal, interrupted, disk >= 0, matches, audio), Not(index < 0), negative=True)
    verify("purging on any raw words loses the only copy of missing speech",
           And(legal, interrupted, partial, never, disk >= 0),
           And(audio, Not(And(never, after >= 0))), negative=True)


def leftovers():
    current, regular, owned, master, due, startup, backup, success = Bools(
        "current regular owned master due startup backup success")
    remove = And(owned, regular, Not(current), Or(due, And(Not(master), startup, backup)))
    counted = And(remove, success)
    verify("an active encode, unrelated name or nonregular path is protected",
           Or(current, Not(owned), Not(regular)), Not(counted))
    verify("a lone derivative waits until the master would expire",
           And(Not(master), Not(due), Not(backup)), Not(remove))
    verify("forgetting UUID derivatives can leave a completed upload behind",
           And(owned, regular, Not(master), Not(current), due, success), Not(counted), negative=True)
    verify("counting attempts as successful deletions can misreport a refused removal",
           And(remove, Not(success)), remove == counted, negative=True)


if __name__ == "__main__":
    leftovers()
    exit_boundary()
    partial_write()
    read_loop()
    correction()
    delivery_cuts()
    relaunch()
