"""Frame recovery for process exit, partial writes and repeated reads.

Offsets identify source bytes, even if sample values happen to be equal.
The model separates application buffering from OS-visible bytes. It does
not assume that the page cache survives loss of power.
"""

from z3 import And, Ints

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
    # A throwing append is uncounted. Subsequent samples follow whatever
    # bytes the stream retained. FLAC consumes only whole two-byte samples.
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


def read_loop():
    frames, cursor, got, limit = Ints("frames cursor received capacity")
    step = And(0 <= cursor, cursor < frames, limit > 0, got > 0, got <= minimum(frames - cursor, limit))
    verify("a nonempty partial read advances without overshoot", step, And(cursor < cursor + got, cursor + got <= frames))
    verify("each nonempty read decreases remaining work", step, frames - (cursor + got) < frames - cursor)
    verify("skipping to the requested count can lose a short read's suffix",
           step, cursor + minimum(frames - cursor, limit) == cursor + got, negative=True)


if __name__ == "__main__":
    exit_boundary()
    partial_write()
    read_loop()
