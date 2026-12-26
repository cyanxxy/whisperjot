"""Compile synchronous sleep and wake bindings with an action recorder."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / "macos/App/Sources/DictationController.swift"


def binding():
    text = APP.read_text()
    probe = (HERE / "Observer.swift").read_text()
    for name in ("willSleep", "didWake"):
        registration = f"forName: NSWorkspace.{name}Notification, object: nil, queue: .main"
        if text.count(registration) != 1:
            raise ValueError(f"review {name} registration")
        body = text.split(registration)[1].split("\n        }\n", 1)[0].strip()
        if not body.startswith(") { [weak self] _ in") or "MainActor.assumeIsolated" not in body:
            raise ValueError(f"review {name} delivery")
        probe = probe.replace(f"/* {name} */", body[2:] + "\n        }")
    return probe


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-sleep-") as directory:
        source = Path(directory) / "Observer.swift"
        source.write_text(binding())
        output = source.with_suffix("")
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", source, "-o", output], check=True)
        subprocess.run([output], check=True)
