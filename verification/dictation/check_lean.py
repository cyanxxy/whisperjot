"""Close the same concrete examples in Lean that the Mac probes consume."""

from itertools import permutations, product
import json
from pathlib import Path
import sys

from verification.lean_check import ROOT, check
from verification.session.check_lean import constructor

HERE = Path(__file__).resolve().parent
THEOREMS = {
    "Dictionary": "protectedSuffix userPriority firstExplicit casingFallback bestEmpty longest "
                  "firstTie singlePass sufficient",
    "Delivery": "wholeAudio fallback independent clearedSafe speechRequired disputedKept discardRequiresNoConflict submitExactly callbackGate "
                "monotone eraseRetired restartIsolates opportunityStep grantBound oneGrantPerSession cancelRevokes",
    "Vocabulary": "termLimit starsFirst allocation countBound protectedTerms byteLimit orderedPrefix maximal stableStars",
    "Batch": "resendExactly noResend usableResult resendError emptyEvidence requests discardExactly "
             "insertionExactly submitFromBatch offlineStable",
    "Menu": "keyLookup ready scopedLast stopExactly pillAgreement gapPriority staleNotification "
            "releaseEndsKeys offlineDiagnosis",
    "Feedback": "insertionReceipt deliveryReceipts errorReceipt clearGate persistent replyReceipt",
}


def boolean(value):
    return "true" if value else "false"


def dictionary(examples):
    # The same heard form can be owned by a term, an alias, or both.
    # Include guesses attached to manual rows, and deliberately put the
    # lower-ranked claimant first in storage in some cases.
    aliases = [("manual", False), ("csv", False), ("manual", True), ("auto", True)]
    owners = [None, ("manual", False), ("csv", True), ("auto", False), ("auto", True)]
    for left, right, owner in product(aliases, aliases, owners):
        for stars in product([False, True], repeat=2 + int(owner is not None)):
            rows = [dict(source=src, learned=guess, term=term, star=stars[i], casing=False)
                    for i, ((src, guess), term) in enumerate(zip((left, right), ("Alpha", "Bravo")))]
            if owner:
                rows.append(dict(source=owner[0], learned=False, term="eCho", star=stars[2], casing=owner[1]))
            order = sorted(range(len(rows)), key=lambda i: (
                not stars[i], rows[i]["source"] == "auto", -i))
            projected = []
            for i in order:
                row = rows[i]
                if i == 2:
                    projected.append(f".term {boolean(row['source'] != 'auto')} {boolean(row['casing'])} 2")
                else:
                    projected.append(f".spelling {boolean(row['learned'])} {i}")
            winners = [i for i in order if i < 2 and not rows[i]["learned"]]
            if not winners and (not owner or owner[0] == "auto"):
                winners = order[:order.index(2)] if owner else order
            if owner and owner[1]:
                winners.append(2)
            examples.add(f"example : Dictionary.rules [{', '.join(projected)}] = {winners} := rfl")
            yield dict(rows=rows, expected=[rows[i]["term"] for i in winners])


def phrases(examples):
    # Tokens 0/1 are words. Token 2 is a longer word sharing a prefix.
    rules = [([0], [1]), ([1], [0, 1]), ([0, 1], [1, 0]), ([0, 1], [0]), ([1, 0, 1], [0])]
    for ordered in (rules, rules[::-1]):
        model = ", ".join(f"⟨{wrong}, {right}⟩" for wrong, right in ordered)
        for size in range(5):
            for tokens in product(range(3), repeat=size):
                tail, output = list(tokens), []
                while tail:
                    hits = [(w, r) for w, r in ordered if tail[:len(w)] == w]
                    wrong, right = max(hits, key=lambda pair: len(pair[0]), default=(tail[:1], tail[:1]))
                    output.extend(right)
                    tail = tail[len(wrong):]
                examples.add(f"example : Dictionary.rewrite [{model}] {size} {list(tokens)} = {output} := rfl")
                yield dict(rules=ordered, input=tokens, output=output)


def delivery(examples):
    streams = dict(off=".off", truncated=".unusable", missing=".unusable", clear=".cleared",
                   rejected="(.final false true)", noise="(.final true false)", live="(.final true true)")
    for stream in ("truncated", "missing", "rejected", "noise", "live"):
        size = 31998 if stream == "truncated" else 32000
        examples.add(f"example : Delivery.reconcile 16000 {size} {boolean(stream == 'missing')} "
                     f"{boolean(stream != 'rejected')} {boolean(stream != 'noise')} = {streams[stream]} := rfl")
    replies = dict(complete="(.words .batch false)", partial="(.words .batch true)",
                   offline=".queued", silence=".silent", live="(.words .live false)")
    for f in ("auth", "modelAccess", "badRequest", "rateLimited", "quotaExhausted", "timeout",
              "localModel", "validation", "network", "safetyBlocked"):
        replies[f] = f"(.failed .{f})"
    for stream, batch in product(streams, replies):
        if batch == "live":
            continue
        answer = dict(clear="validation", noise="silence", live="live").get(stream, batch)
        fallback = stream not in ("clear", "noise", "live")
        live, reply = streams[stream], replies[answer]
        examples.add(f"example : Delivery.useBatch {live} = {boolean(fallback)} := rfl")
        examples.add(f"example : Delivery.resolve {live} {replies[batch]} = {reply} := rfl")
        storage = "manual" if stream == "noise" else "discard" if answer == "silence" else "ordinary"
        examples.add(f"example : Delivery.storage {live} {replies[batch]} = .{storage} := rfl")
        for gap in ["none", "route", "opening", "middle"]:
            damaged = gap in ("opening", "middle")
            words = answer in ("complete", "partial", "live")
            warning = "model" if answer == "partial" else "mic" if damaged and words else None
            expected = f"some .{warning}" if warning else "none"
            submit = words and not warning
            examples.add(f"example : Delivery.warning {boolean(damaged)} {reply} = {expected} := rfl")
            examples.add(f"example : Delivery.submit ⟨7, .transcribing⟩ 7 {reply} {boolean(damaged)}"
                         f" = {boolean(submit)} := rfl")
            yield dict(stream=stream, batch=batch, useBatch=fallback, gap=gap, answer=answer,
                       warning=warning, submit=submit)


def restarts(examples):
    # Same six delivery orders and nine retired reply pairs as
    # testRetiredRepliesAcrossTwoRestarts. Ordinals start at one in Lean.
    start = [".localEvent ." + event for event in ("hotkeyBegin", "engineStarted", "finalize", "audioFinalized")]
    begin = (start + [".localEvent .cancel"]) * 2 + start
    complete = "(.words .batch false)"
    replies = (complete, "(.words .batch true)", "(.failed .auth)")
    for order in permutations(range(3)):
        for first, second in product(replies, repeat=2):
            answers = [first, second, complete]
            trace = begin.copy()
            for index in order:
                trace.append(f".callback {index + 1} {answers[index]}")
                if index == 2:
                    trace.append(".localEvent .inserted")
            examples.add(f"example : let xs : List Delivery.Input := [{', '.join(trace)}]; "
                         "let initial : Delivery.Owner := ⟨0, .idle⟩; "
                         "(xs.foldl Delivery.advance initial, "
                         "[1, 2, 3].map (fun i => Delivery.grantCount i initial xs)) = "
                         "(⟨3, .done .inserted⟩, [0, 0, 1]) := rfl")


def vocabulary(examples):
    # All term costs include one byte of overhead. Vary width so an
    # over-budget term can be followed by one that would fit.
    own = ["Star", "étoile", "کلمه", "Dictionary", "b"]
    extra = ["界", "z"]
    for stars in range(len(own) + 1):
        for count in range(len(extra) + 1):
            words = own + extra[:count]
            widths = [len(t.encode("utf-8")) for t in words]
            for budget in range(sum(widths) + len(words) + 1):
                used = 0
                expected = []
                for term, width in zip(words, widths):
                    used += width + 1
                    if used > budget:
                        break
                    expected.append(term)
                examples.add(f"example : Vocabulary.fit id {budget} {widths} = {widths[:len(expected)]} := rfl")
                yield dict(terms=own, stars=stars, hints=extra[:count], budget=budget, expected=expected)


def slots(examples):
    for cap in (100, 1000):
        for count in (cap - 31, cap - 30, cap - 29, cap, cap + 5):
            for stars in sorted({0, cap - 31, min(count, cap - 29), count}):
                for hints in (0, 1, 29, 30):
                    # Allocate in priority order, then send Dictionary terms first.
                    extra = min(hints, cap - min(stars, cap))
                    own = min(count, cap - extra)
                    examples.add(f"example : Vocabulary.slots {cap} {min(stars, cap)} {min(count, cap)}"
                                 f" {hints} = ({own}, {extra}) := rfl")
                    yield dict(cap=cap, count=count, stars=stars, hints=hints, own=own, extra=extra)


def batch(examples):
    from verification.speech.cases import cases

    answers = dict(valid="(.valid false)", partial="(.valid true)", empty=".empty", foreign=".foreign",
                   offline=".offline", auth="(.error .auth)", local=".empty")
    outcomes = dict(insert="(.words .batch false)", partial="(.words .batch true)", discard=".silent", keep="(.failed .validation)",
                    queue=".queued", auth="(.failed .auth)")

    def check_row(row):
        frames, level, gate, first, second, scans, calls, result = row
        examples.add(f"example : Batch.run {frames} {boolean(level == 'quiet')} .{gate}"
                     f" {boolean(second == 'local')} {answers[first]} {answers[second]}"
                     f" = ⟨{scans}, {calls}, {outcomes[result]}⟩ := rfl")

    # Also close the existing end-to-end corpus, including the 400 ms cutoff.
    for row in cases():
        check_row(row)
    primary = [name for name in answers if name != "local"]
    for n, level, gate, first, second in product(
            (7999, 8000), ("quiet", "loud"), ("yes", "unknown", "no"), primary, answers):
        scans = 1
        calls = 0
        result = "discard"
        if gate != "no":
            sent = [first]
            if n >= 8000 and first in ("empty", "foreign") and second != "local":
                sent.append(second)
            calls = len(sent)
            outcome = {"valid": "insert", "partial": "partial", "offline": "queue", "auth": "auth"}.get(sent[-1])
            evidence = gate == "yes" or "foreign" in sent or (level == "loud" and n >= 8000)
            result = outcome or ("keep" if evidence else "discard")
        row = (n, level, gate, first, second, scans, calls, result)
        check_row(row)
        yield " ".join(map(str, row))


def setup(examples):
    flags = (False, True)
    for grant, active, mic, key in product(("denied", "someApps", "allApps"), flags, flags, flags):
        checks = [(grant == "denied", "accessibility"), (not mic, "microphone"), (not key, "apiKey"),
                  (not active, "keyInactive"), (grant == "someApps", "accessibilitySomeApps")]
        gap = next((name for missing, name in checks if missing), None)
        read = mic and grant != "denied"
        expected = "some ." + gap if gap else "none"
        examples.add(f"example : Menu.setup .{grant} {boolean(active)} {boolean(mic)} {boolean(key)}"
                     f" = ({expected}, {boolean(read)}) := rfl")
        yield (grant, active, mic, key, gap, read)


def menu(examples, state, receipt, problem):
    for gap in (None, "accessibility", "accessibilitySomeApps", "microphone", "apiKey", "keyInactive"):
        stop = receipt in ("held", "locked")
        if stop:
            icon, line = "listening", f".listen {boolean(receipt == 'locked')}"
        elif receipt == "processing":
            icon, line = "processing", ".processing"
        elif gap and (gap != "accessibilitySomeApps" or problem == "clear"):
            icon = "idle" if gap == "accessibilitySomeApps" else "attention"
            line = f".setupGap .{gap}"
        else:
            icon = "idle" if problem == "clear" else "attention"
            line = f".diagnosis .{problem}"
        gap_expr = f"(some .{gap})" if gap else "none"
        examples.add(f"example : Menu.display {constructor(state)} {gap_expr} .{problem}"
                     f" = ⟨.{icon}, {line}, {boolean(stop)}, {gap_expr}⟩ := rfl")


def feedback(examples):
    vector = json.loads((ROOT.parent / "shared/vectors/state-machine.json").read_text())
    receipts = dict(idle="rest", cancelled="rest", warming="held", recording="held",
                    finalizing="processing", transcribing="processing", inserting="processing",
                    inserted="inserted", copiedToClipboard="copied", awaitingChip="interrupted",
                    heldForSecureField="secure", queuedForRetry="queued", silent="silent")
    receipts["recording:locked"] = "locked"
    for state, old in product(vector["states"], ("clear", "auth", "modelAccess")):
        tag, _, value = state.partition(":")
        if tag == "failed":
            receipt = "error"
            model = f"(.error .{value})"
        else:
            receipt = receipts[value if tag == "done" else state]
            model = {"held": "(.listening false)", "locked": "(.listening true)"}.get(receipt, "." + receipt)
        updated = old
        if state in ("failed:auth", "failed:modelAccess"):
            updated = value
        elif receipt in ("inserted", "copied", "interrupted", "secure"):
            updated = "clear"
        examples.add(f"example : Feedback.present {constructor(state)} = {model} := rfl")
        examples.add(f"example : Feedback.remember .{old} {constructor(state)} = .{updated} := rfl")
        menu(examples, state, receipt, updated)
        yield dict(state=state, old=old, receipt=receipt, updated=updated)


def main(path):
    examples = set()
    restarts(examples)
    generators = (dictionary, phrases, delivery, feedback, setup, vocabulary, slots, batch)
    cases = {f.__name__: list(f(examples)) for f in generators}
    names = [f"{ns}.{name}" for ns, group in THEOREMS.items() for name in group.split()]
    version = check([HERE / "Menu.lean", HERE / "Dictionary.lean", HERE / "Vocabulary.lean"],
                    names, sorted(examples),
                    imports=[ROOT / "session/Session.lean", HERE / "Delivery.lean", HERE / "Batch.lean"])
    path.write_text(json.dumps(cases))
    print(f"PASS Lean {version}: {len(names)} dictation theorems, {len(examples)} closed examples",
          {key: len(rows) for key, rows in cases.items()})


if __name__ == "__main__":
    main(Path(sys.argv[1]))
