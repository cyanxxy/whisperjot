"""Compile the Mac menu action and History Copy against recording adapters."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / "macos/App/Sources"


def method(text, signature):
    if text.count(signature) != 1:
        raise ValueError(f"review extraction of {signature}")
    start = text.index(signature)
    return text[start:text.index("\n    }", start) + 6]


def source():
    settings = (APP / "DictationController.swift").read_text()
    menu = (APP / "StatusItem/StatusItemController.swift").read_text()
    history = (APP / "Windows/HistoryWindow.swift").read_text()
    launch = (APP / "AppDelegate.swift").read_text()
    if ('action: #selector(pasteLastTranscript)' not in menu or 'pasteLastTranscript() { onPasteLast() }' not in menu
            or 'controller?.pasteLastTranscript()' not in launch or 'self.coordinator.clearLastResult()' not in settings
            or 'Self.copyToPasteboard(record.displayText)' not in history or 'HistoryPane.copyToPasteboard(shownText)' not in history):
        raise ValueError("review Mac menu, clear and History copy connections")
    action = method(settings, "    func pasteLastTranscript()")
    if action.count("Task { @MainActor") != 1:
        raise ValueError("review asynchronous paste scheduling")
    return ((HERE / "Menu.swift").read_text()
            .replace("/* paste */", action.replace("Task { @MainActor", "task = Task { @MainActor"))
            .replace("/* copy */", method(history, "    static func copyToPasteboard(")))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-paste-menu-") as directory:
        path = Path(directory) / "Menu.swift"
        path.write_text(source())
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", path.with_suffix("")], check=True)
        subprocess.run([path.with_suffix("")], check=True)
