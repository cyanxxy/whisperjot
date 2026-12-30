"""Frame identities for a serial writer and synchronous PCM sink.

Run as python -m verification.capture.induction. The model starts with
the converted PCM stream. Its positions identify samples even when their
values coincide. A successful write appends a whole immutable packet.
"""

from z3 import And, If, Implies, Ints, Not, get_version_string

from verification.audio.prove import verify


def writer():
    # At a packet boundary, processed frames are either on disk or
    # refused. Under the active-sink assumption every committed frame has
    # exactly one peer at the sink. Deliveries are serialized by the writer.
    received, done, dropped, disk, sent, size = Ints("received processed dropped disk sent frames")

    def boundary(total, consumed, lost, saved, forwarded):
        return And(total >= consumed, lost >= 0, saved >= 0,
                   consumed == lost + saved, forwarded == saved)

    ready = boundary(received, done, dropped, disk, sent)
    packet = And(ready, size > 0, done + size <= received)
    verify("capture starts empty", True, boundary(0, 0, 0, 0, 0))
    verify("arrival preserves accounting", And(ready, size > 0),
           boundary(received + size, done, dropped, disk, sent))
    verify("refusal or skip consumes input without extending either output", packet,
           boundary(received, done + size, dropped + size, disk, sent))
    verify("successful packet is committed before forwarding and reduces the queue", packet,
           And(sent < disk + size, boundary(received, done + size, dropped, disk + size, sent + size),
               received - done - size < received - done))
    verify("forward before disk append", packet, sent + size <= disk, negative=True)

    # Pointwise induction over arbitrary adjacent or nonadjacent output
    # positions. The old invariant is assumed only inside the old prefix.
    i, j, old_i, old_j, sent_i = Ints("i j origin_i origin_j sink_i")
    prefix = And(packet, 0 <= i, i <= j, j < disk + size,
                 Implies(i < disk, And(0 <= old_i, old_i < done, old_i == sent_i)),
                 Implies(j < disk, And(0 <= old_j, old_j < done)),
                 Implies(And(i < j, j < disk), old_i < old_j))
    next_i = If(i < disk, old_i, done + i - disk)
    next_j = If(j < disk, old_j, done + j - disk)
    next_sent = If(i < sent, sent_i, done + i - sent)
    verify("disk positions retain strict capture order after append", prefix,
           And(0 <= next_i, next_i < done + size, Implies(i < j, next_i < next_j)))
    verify("every forwarded position matches disk provenance", prefix, next_i == next_sent)
    repeat_first = If(j == disk + 1, done, next_j)
    verify("repeat the first sample in a new packet", And(prefix, i >= disk, i < j),
           next_i < repeat_first, negative=True)
    verify("a drained queue accounts for every received frame", And(ready, received == done),
           And(received == sent + dropped, Implies(dropped == 0, sent == received)))


def warnings():
    # Disjoint cases. A restart is observed by the device thread between
    # writes, with no refused frames. A conversion/write failure is observed
    # by the writer in the absence of a restart or terminal capture error.
    captured, written, queued = Ints("captured written queued")
    restart = And(0 <= written, queued >= 0, written + queued == captured)
    verify("sampling the writer on the device thread undercounts by the outstanding frames", restart,
           And(captured - written == queued, (written != captured) == (queued > 0)))
    verify("the old marker misclassified a restart exactly with an empty file", restart,
           And(captured > 0, Not(written > 0)) == And(queued > 0, queued == captured))
    refused, = Ints("refused_backlog")
    marker = written + queued - refused
    verify("the FIFO marker counts committed pre-restart frames", And(restart, 0 <= refused, refused <= queued),
           And(marker == captured - refused, marker >= written, (marker > 0) == (captured > refused)))
    verify("sampling the writer instead of queueing a seam", restart, written == captured, negative=True)

    # A refused packet sets the sticky positive-gap flag only if some
    # earlier packet reached disk. The first refusal may instead be at 0.
    before, after, failed = Ints("saved_before saved_after rejected")
    run = And(before >= 0, after >= 0, before + after > 0, failed > 0)
    warned = before > 0
    opening = And(before == 0, failed > 0)
    verify("Mac warns on either an opening loss or a positive gap", run, opening | warned)
    verify("a positive offset alone misses leading refusals", run, warned, negative=True)
    verify("Windows distinguishes a refused opening packet from a startup seam", run,
           And(opening == (after == before + after), opening | warned))


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    writer()
    warnings()
