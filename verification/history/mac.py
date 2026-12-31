"""Compile the History pane's label and Retry rules without rendering SwiftUI."""

from pathlib import Path
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
MAC = HERE.parents[1] / "macos"


def method(text, name):
    marker = f"func {name}("
    if text.count(marker) != 1:
        raise ValueError(f"review extraction of {name}")
    start = text.rfind("\n", 0, text.index(marker))
    return text[start:text.index("\n    }", start) + len("\n    }")]


def pane():
    source = (MAC / "App/Sources/Windows/HistoryWindow.swift").read_text()
    meta = (MAC / "JotCore/Sources/HistoryStore/SessionMeta.swift").read_text()
    store = (MAC / "JotCore/Sources/HistoryStore/HistoryStore.swift").read_text()
    actions = (MAC / "JotCore/Sources/HistoryStore/HistoryActions.swift").read_text()
    attention = actions.split("extension DictationRecord {", 1)[1].split("    func belongs(", 1)[0]
    codes, = [line for line in store.splitlines() if "static let transientErrorCodes =" in line]
    status = meta[meta.index("    public enum Status:"):].split("\n    }", 1)[0] + "\n    }"
    guards = re.findall(r'if (.+) \{\n +Button\("Retry"\) \{\n +onRetry\(record\)', source)
    if len(guards) != 1:
        raise ValueError("review the attention-row Retry condition")
    retry = re.findall(r'if (.+) \{\n +Button\("Retry Transcription"\) \{ onRetry\((record)?\) \}', source)
    if (len(retry) != 2 or [arg for _, arg in retry] != ["record", ""]
            or source.count('Button("Retry Transcription")') != 2 or ".disabled(" in source):
        raise ValueError("review Retry availability in the context menu and detail sheet")
    if "HistoryPane.statusDisplayName(record)" not in source or "Text(Self.attentionTitle(record))" not in source:
        raise ValueError("review the History status bindings")
    if "records.filter(\\.needsAttention)" not in source:
        raise ValueError("review the Core attention selection")
    methods = ["retriesItself", "waitingTitle", "attentionTitle",
               "statusDisplayName", "plainStatusName"]
    return ((HERE / "HistoryProbe.swift").read_text()
            .replace("/* status */", status)
            .replace("/* attention predicate */", attention)
            .replace("/* codes */", codes)
            .replace("/* methods */", "\n".join(method(source, name) for name in methods))
            .replace("/* attention guard */", guards[0])
            .replace("/* timeline guard */", retry[0][0])
            .replace("/* detail guard */", retry[1][0]))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-history-") as name:
        path = Path(name) / "Probe.swift"
        path.write_text(pane())
        executable = path.with_suffix("")
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", executable], check=True)
        subprocess.run([executable], check=True)
