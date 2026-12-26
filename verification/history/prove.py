"""Inductive row synchronization obligations for Core/Presentation/RowSync.cs.

Rename each target id by its final index. After removing absent ids, a row
therefore has an integer rank in [0, target length). The prefix below i
is final and all other rows have distinct ranks >= i. j is arbitrary.
"""

from z3 import And, Bool, If, Implies, Ints, Not, Or, get_version_string

from verification.audio.prove import verify


def move(j, source, dest):
    # ObservableCollection<T>.Move (Microsoft .NET 10, checked 2026-12-26).
    # Remove at source then insert at dest, whose index is the final one.
    after_remove = If(j < source, j, j - 1)
    return If(j == source, dest, If(after_remove < dest, after_remove, after_remove + 1))


def prove_moves():
    size, source, dest, j, k = Ints("size source dest j k")
    valid = And(0 <= source, source < size, 0 <= dest, dest < size)
    row = And(valid, 0 <= j, j < size)
    mapped = move(j, source, dest)
    verify("move maps every index inside the list", row, And(0 <= mapped, mapped < size))
    verify("the reverse move recovers every old index", row, move(mapped, dest, source) == j)
    verify("a move cannot collide or reorder unaffected rows",
           And(row, j < k, k < size),
           And(mapped != move(k, source, dest),
               Implies(And(j != source, k != source), mapped < move(k, source, dest))))
    verify("a move inside the suffix leaves the finished prefix intact",
           And(row, j < source, j < dest), mapped == j)


def prove_sync():
    n, m, i, j, k, rank, at = Ints("target size prefix index other rank found")
    # Backward removal. Indices below the deletion point have not yet
    # been visited. All retained rows above it have already been checked.
    delete = And(0 <= i, i < m, 0 <= j, j < m, j != i)
    shifted = If(j < i, j, j - 1)
    verify("pruning keeps the next unchecked index and every other row", delete,
           And(0 <= shifted, shifted < m - 1, If(shifted < i, shifted, shifted + 1) == j,
               Implies(j < i, shifted == j)))
    verify("pruning preserves uniqueness and order",
           And(delete, j < k, k < m, k != i), shifted < If(k < i, k, k - 1))
    # A missing target rank implies m < n by uniqueness. A found rank
    # cannot occur before i because the preceding ranks already match.
    active = And(0 <= i, i <= m, m <= n, i < n)
    missing = And(active, m < n)
    inserted = If(j < i, j, j + 1)
    verify("insert at the boundary creates exactly one free slot",
           And(missing, 0 <= j, j < m),
           And(0 <= inserted, inserted < m + 1, inserted != i,
               If(inserted < i, inserted, inserted - 1) == j, Implies(j < i, inserted == j)))
    verify("the new row extends the prefix and stays inside the target", missing,
           And(i < m + 1, m + 1 <= n, i + 1 <= m + 1))
    found = And(active, i <= at, at < m)
    adjacent = And(found, at == i + 1, i < rank, rank < n)
    dest = If(rank < m - 1, rank, m - 1)
    verify("adjacent optimization moves the displaced row strictly right", adjacent,
           And(i < dest, dest < m, move(at, i, dest) == i))
    verify("the adjacent move needs its clamp when later ids are absent", adjacent,
           rank < m, negative=True)
    verify("moving the neighbor left by zero cannot expose the target", adjacent,
           move(at, i, i) == i, negative=True)
    # The displaced front row can have any higher rank. In the other
    # branch even an already correct index is modeled by an identity move.
    pick = And(found, Implies(at == i + 1, And(i < rank, rank < n)))
    source = If(at == i + 1, i, at)
    landing = If(at == i + 1, dest, i)
    verify("every found branch puts the wanted id at the boundary", pick,
           And(i <= source, source < m, i <= landing, landing < m, move(at, source, landing) == i))
    verify("all other suffix ranks remain in the unfinished suffix",
           And(pick, i <= j, j < m, j != at), move(j, source, landing) > i)
    prior, desired = Ints("prior_value target_value")
    same = prior == desired
    verify("replacing only changed content makes the fixed row read as requested", found,
           If(same, prior, desired) == desired)
    verify("skipping a changed payload loses the update", And(found, Not(same)), prior == desired, negative=True)
    verify("each step decreases the unfinished target length", active,
           And(i + 1 <= n, n - (i + 1) < n - i))
    verify("a finished prefix fills the target exactly", And(0 <= i, i <= m, m <= n, i == n), m == n)


def prove_history():
    # Keep visual eligibility separate from the independent manual path.
    audio, words, other = Bool("audio"), Bool("words"), Bool("waiting_for_other_service")
    windows = If(other, audio, Or(audio, words))
    mac_attention = Or(audio, words)
    verify("exact gap between Windows Retry and available audio", True,
           And(windows, Not(audio)) == And(words, Not(audio), Not(other)))
    verify("Mac attention Retry can outlive the audio only with saved words", True,
           And(mac_attention, Not(audio)) == And(words, Not(audio)))
    # Queued textless rows with usable audio, no active session and retry
    # budget remaining. The SQL filter excludes older recovered recordings.
    recovered, missing, known, matches = (Bool(s) for s in ("recovered", "legacy", "known", "matches"))
    provider = And(Implies(matches, known), Implies(missing, Not(known)))
    automatic = And(Not(recovered), Or(missing, matches))
    waiting_elsewhere = And(known, Not(matches))
    windows_promise = And(Not(recovered), Not(waiting_elsewhere))
    verify("exact Windows automatic-retry mismatch for unrecognized providers", provider,
           And(windows_promise, Not(automatic)) == And(Not(recovered), Not(missing), Not(known)))
    verify("older interruptions never go to an automatic engine",
           And(provider, recovered), Not(automatic))


def prove_refresh():
    # A request increments generation on the UI thread, then suspends
    # until both the list and the statistics are available. No reentrant
    # refresh or wraparound between the check and the two UI writes.
    requested, shown, reply, stats = Ints("latest shown reply stats")
    closed = Bool("closed")
    stable = And(0 <= shown, shown <= requested, stats == shown)
    valid = And(stable, 0 < reply, reply <= requested)
    accept = And(Not(closed), reply == requested)
    next_rows = If(accept, reply, shown)
    next_stats = If(accept, reply, stats)
    verify("starting a refresh cannot invalidate the displayed snapshot", stable,
           And(shown < requested + 1, stats == shown))
    verify("a completion cannot rewind rows or separate them from their totals", valid,
           And(next_rows >= shown, next_rows <= requested, next_stats == next_rows))
    verify("closed pages and superseded reads cannot publish", valid,
           Implies(Or(closed, reply < requested), And(next_rows == shown, next_stats == stats)))
    verify("the latest open completion publishes both results", And(valid, Not(closed), reply == requested),
           And(next_rows == requested, next_stats == requested))
    verify("accepting a superseded read can rewind the display", And(valid, Not(closed), reply < requested),
           reply >= shown, negative=True)
    verify("publishing statistics before the generation check can split a snapshot", valid,
           next_rows == reply, negative=True)


if __name__ == "__main__":
    if get_version_string() != "4.16.0":
        raise RuntimeError("Run scripts/verify.sh with z3-solver 4.16.0.0")
    prove_moves()
    prove_sync()
    prove_history()
    prove_refresh()
