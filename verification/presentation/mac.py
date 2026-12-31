"""Compile the app's outcome, missing-words and deferred pill decisions."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
MAC = HERE.parents[1] / "macos"


def method(text, name):
    marker = f"    private func {name}("
    if text.count(marker) != 1:
        raise ValueError(f"review announcement extraction for {name}")
    start = text.index(marker)
    return text[start:text.index("\n    }", start) + len("\n    }")]


def notice_bindings(app):
    # Extract the callbacks themselves. Nearby startup code can schedule
    # disk maintenance, which must never run inside this UI replay.
    def callback(name):
        marker = f"        {name} = "
        if app.count(marker) != 1:
            raise ValueError(f"review announcement callback: {name}")
        start = app.index(marker)
        return app[start:app.index("\n        }", start) + len("\n        }")] + "\n"

    return callback("coordinator.onWordsMissing") + callback("queue.onDrained")


def source():
    app = (MAC / "App/Sources/DictationController.swift").read_text()
    state = (MAC / "JotCore/Sources/SessionCoordinator/DictationStateMachine.swift").read_text()
    start = state.index("public enum DictationOutcome:")
    outcome = state[start:state.index("\n}", start) + 2]
    adapter = (MAC / "JotCore/Sources/InsertionEngine/PasteInserter.swift").read_text()
    system = adapter.split("final class SystemPasteboard: PasteboardStore {")[1].split("\n}")[0]
    writes = system[system.index("    func replaceContents("):]
    if writes.count("pasteboard.writeObjects(") != 1:
        raise ValueError("review the shared pasteboard commit")
    board = (HERE / "Board.swift").read_text().replace("/* writes */", writes)
    methods = ["handleOutcome", "showBackgroundNotice", "drainDeferredPill", "showNotice"]
    return ((HERE / "Pill.swift").read_text()
            .replace("/* outcome type */", outcome + "\n" + board)
            .replace("/* bind */", notice_bindings(app))
            .replace("/* decisions */", "\n".join(method(app, name) for name in methods)))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-notice-") as name:
        path = Path(name) / "Pill.swift"
        path.write_text(source())
        binary = path.with_suffix("")
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", binary], check=True)
        subprocess.run([binary], check=True)
