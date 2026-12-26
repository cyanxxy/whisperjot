"""Compile the production warm-engine pool with a deterministic scheduler."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
MAC = HERE.parents[1] / "macos"


def source():
    controller = (MAC / "App/Sources/DictationController.swift").read_text()
    for call in ("warmEngines.take()", "warmEngines.refresh()", "warmEngines.prewarmNext()"):
        if call not in controller:
            raise ValueError(f"review pool callers: {call}")
    code = (MAC / "JotCore/Sources/AudioEngine/WarmEnginePool.swift").read_text()
    code = code[code.index("@MainActor\npublic final class WarmEnginePool"):]
    for old, new in [
        ("AVCaptureDevice.authorizationStatus(for: .audio) == .authorized", "Harness.allowed"),
        ("Task.detached(priority: .utility) {", "Harness.schedule { [self] in"),
        ("await MainActor.run {", "Harness.publish {"),
        ('Log.audio.info("warm capture graph went stale mid-build — rebuilding")', ''),
    ]:
        if code.count(old) != 1:
            raise ValueError(f"review warm graph scheduler: {old}")
        code = code.replace(old, new)
    if "Task." in code or "AVCapture" in code:
        raise ValueError("review warm graph platform boundary")
    return (HERE / "Pool.swift").read_text().replace("/* pool */", code)


def run(code):
    with tempfile.TemporaryDirectory(prefix="jot-pool-") as directory:
        path = Path(directory) / "Pool.swift"
        path.write_text(code)
        binary = path.with_suffix("")
        subprocess.run(["swiftc", "-O", "-swift-version", "6", "-parse-as-library", path, "-o", binary], check=True)
        result = subprocess.run([binary], check=True, stdout=subprocess.PIPE, text=True)
        print(result.stdout.strip())
        return int(not result.stdout.startswith("PASS warm graph: 823543 "))


if __name__ == "__main__":
    raise SystemExit(run(source()))
