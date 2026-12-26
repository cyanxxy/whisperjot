"""Run EngineHTTP.post with an exact scripted wake time and no real I/O."""

from pathlib import Path
import subprocess
import tempfile

from verification.hud.mac import CORE, block, once


def source():
    engine = (CORE / "TranscriptionClient/Engines/EngineHTTP.swift").read_text()
    limit, = [line for line in engine.splitlines() if "static let maxInlineWait:" in line]
    method = block(engine, "    public func post(\n        _ url: URL, body: Data,")
    log, = [line for line in method.splitlines() if "Log.transcription." in line]
    method = once(method, log, "")
    if method.count("ContinuousClock.now") != 3 or method.count("await send(") != 2:
        raise ValueError("review retry and clock extraction")
    method = once(method.replace("ContinuousClock.now", "now"), "Task.sleep(", "pause(")
    methods = [limit, method, block(engine, "    static func inlineWait("), block(engine, "    static func retryAfter(")]
    probe = Path(__file__).with_name("Wake.swift").read_text()
    return once(probe, "    /* production */", "\n".join(methods))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-wake-") as directory:
        path = Path(directory)
        (path / "Wake.swift").write_text(source())
        subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "6", "Wake.swift", "-o", "wake"],
                       cwd=path, check=True)
        raise SystemExit(subprocess.run([path / "wake"], timeout=30).returncode)
