"""Contract examples for speech, empty answers and the language check.

Each entry gives a sample count, signal, detector verdict, primary and
second answers, followed by expected detector and engine calls and outcome.
The two cores read the same text without depending on the solver.
"""


def cases():
    # Boundaries at 400 ms for local discard, 500 ms for F9a and 600 ms
    # for the current implementation. The spec leaves the middle ground
    # (400-499 ms) open, so test only successful recognition there.
    yield 6399, "loud", "yes", "valid", "empty", 0, 0, "discard"
    for frames in (6400, 6401, 7999):
        yield frames, "loud", "yes", "valid", "empty", 1, 1, "insert"
    for frames in (8000, 8001, 9599, 9600, 9601, 16000):
        yield frames, "loud", "yes", "empty", "empty", 1, 2, "keep"
        yield frames, "loud", "yes", "empty", "valid", 1, 2, "insert"
        yield frames, "loud", "yes", "foreign", "foreign", 1, 2, "keep"
        yield frames, "loud", "yes", "empty", "local", 1, 1, "keep"
    for frames in (8000, 9600):
        yield frames, "loud", "yes", "empty", "offline", 1, 2, "queue"
        yield frames, "loud", "no", "valid", "empty", 1, 0, "discard"
        yield frames, "loud", "unknown", "valid", "empty", 1, 1, "insert"
        yield frames, "loud", "off", "valid", "empty", 0, 1, "insert"
        yield frames, "quiet", "yes", "empty", "empty", 1, 2, "keep"
        yield frames, "quiet", "yes", "valid", "empty", 1, 1, "insert"
    yield 9600, "quiet", "unknown", "empty", "empty", 1, 2, "discard"
    yield 9600, "quiet", "unknown", "foreign", "foreign", 1, 2, "keep"
    yield 9600, "quiet", "unknown", "foreign", "valid", 1, 2, "insert"
    yield 9600, "loud", "yes", "foreign", "valid", 1, 2, "insert"


if __name__ == "__main__":
    for case in cases():
        print(*case)
