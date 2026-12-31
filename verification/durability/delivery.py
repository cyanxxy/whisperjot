"""Mac process cuts from a batch request through the insertion receipt."""

import asyncio
from dataclasses import asdict, dataclass, replace
from itertools import product
import json
import os
from pathlib import Path
import subprocess
import tempfile
from typing import Optional

from verification.durability.processes import PACKAGE, fixture, normal, stop_at_sink

RECEIPTS = ("inserted", "copiedToClipboard", "awaitingChip", "heldSecure")


@dataclass(frozen=True)
class Snapshot:
    status: Optional[str]
    index: Optional[str]
    text: Optional[str]
    audio: bool
    indexText: Optional[str] = None


def cuts(purge):
    # The controller upserts after the file replacement and purges last.
    recording = Snapshot("recorded", "recorded", None, True)
    yield "request", recording
    saved = replace(recording, status="transcribing", text="clean")
    yield "saved", saved
    indexed = replace(saved, index=saved.status)
    yield "indexed", indexed
    placing = replace(indexed, audio=not purge)
    yield "placing", placing
    yield "edited", replace(placing, text="fixed")
    yield "deleted", Snapshot(None, None, None, False)
    for status in RECEIPTS:
        yield status, replace(placing, status=status, index=status)

    # Refuse the first transcript write. A subsequent correction copies the
    # raw words from SQLite while retaining the file's previous status.
    yield "rescued", replace(recording, text="fixed")
    yield "rescuedReceipt", Snapshot("inserted", "inserted", "fixed", not purge)
    yield "indexOnly", replace(recording, index="transcribing", indexText="clean")
    yield "indexOnlyReceipt", replace(recording, index="inserted", indexText="clean")


def recover(before, switched, purge):
    if before.status not in ("recorded", "transcribing"):
        return before, 0
    if before.indexText is not None:
        final = before.index if before.index in RECEIPTS else "recovered"
        return Snapshot(final, final, before.indexText, not purge), 0
    if not before.text and switched:
        return Snapshot("queuedForRetry", "queuedForRetry", None, True), 0
    return Snapshot("recovered", "recovered", before.text or "retry", not purge), int(not before.text)


def cases():
    for never, partial, switched in product((False, True), repeat=3):
        purge = never and not partial
        for cut, before in cuts(purge):
            after, calls = recover(before, switched, purge)
            if recover(after, not switched, purge) != (after, 0):
                raise AssertionError(f"second recovery changed {after}")
            yield dict(cut=cut, never=never, partial=partial, switched=switched,
                       before=asdict(before), after=asdict(after), calls=calls)


def main():
    runner = subprocess.check_output(["xcrun", "--find", "xctest"], text=True).strip()
    bundle = PACKAGE / ".build/debug/JotCoreTests.xctest"

    def command(method):
        return [runner, "-XCTest", f"JotCoreTests.CaptureExitWorker/{method}", bundle]

    # Recheck the controller order if its History subscription changes.
    controller = (PACKAGE.parent / "App/Sources/DictationController.swift").read_text()
    start = "coordinator.onSessionUpdate = { [historyStore] meta, folder in"
    if controller.count(start) != 1:
        raise ValueError("review History subscription")
    callback = controller.split(start)[1].split("\n        }")[0]
    statements = [line.strip() for line in callback.splitlines() if line.strip() and not line.strip().startswith("//")]
    helper = (PACKAGE / "Sources/HistoryStore/RetentionPolicy.swift").read_text().split(
        "public static func indexAndPurge(")[1].split("\n    }")[0]
    if (statements != ["HistoryStore.indexAndPurge(meta: meta, folder: folder, store: historyStore)"]
            or helper.index("store?.upsert(") > helper.index("RetentionPolicy.purgeAudioIfNeverKeep(")):
        raise ValueError("review History callback and delivery cut positions")
    startup = controller.split("private func startHistoryServices() {")[1].split("guard let historyStore else")[0]
    if (start not in startup or "RetentionPolicy().purgeExpiredAudio(cleanOrphans: true)" not in startup
            or "if historyStore == nil { HistoryStore.finishDiscardCleanup() }" not in startup):
        raise ValueError("retention must still run if the index cannot open")

    with tempfile.TemporaryDirectory(prefix="jot-delivery-") as directory:
        root = fixture(Path(directory))
        scripts = list(cases())
        if len(scripts) != 112:
            raise ValueError("review delivery coverage")
        for i, script in enumerate(scripts):
            target = fixture(root / str(i))
            (target / "case.json").write_text(json.dumps(script))
            env = dict(os.environ, JOT_EXIT_MODE="deliver", JOT_EXIT_ROOT=str(target))
            try:
                asyncio.run(stop_at_sink(command("testDeliver"), env, marker="AT_DELIVERY"))
            except Exception as error:
                raise RuntimeError(f"failed at delivery case {i}: {script}") from error
        env = dict(os.environ, JOT_EXIT_MODE="relaunch", JOT_EXIT_ROOT=str(root), JOT_EXIT_COUNT=str(len(scripts)))
        normal(command("testRelaunch"), env, "testRelaunch]' passed")
        print(f"PASS Mac delivery: {len(scripts)} process exits, two scans and a launch drain per recording")


if __name__ == "__main__":
    main()
