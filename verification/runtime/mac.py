"""Compile the JOT_GGUF actor and LongClip against a scripted device."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1] / "macos/JotCore/Sources"
GGUF = SRC / "TranscriptionClient/GGUF"


def replace_span(code, first, last, substitute=""):
    start = code.index(first)
    return code[:start] + substitute + code[code.index(last, start):]


def isolate():
    source = (GGUF / "GGUFEngine.swift").read_text()
    actor = source[source.index("actor GGUFRuntime {"):source.index("extension Array where Element == String")]
    actor = actor.replace("    private init() {}", "    private var device = Device()")
    actor = replace_span(actor, "        var params = transcribe_run_params()", "        switch status {",
                         "        let status = device.run(session)\n")
    actor = replace_span(actor, "    private static func text(of session:", "    /// Loads the model without running")
    actor = replace_span(actor, "    private static func reportedCeiling(", "    func unload()")
    for first, last in [
        ("OpaquePointer", "Int"), ("Self.text(of: session)", "device.read(session)"),
        ("TranscribeNative.hasMetal", "device.metal"), ("transcribe_open(", "device.open("),
        ("Self.reportedCeiling(of: created)", "0"), ("transcribe_session_free(session)", "device.free(session)"),
    ]:
        if first not in actor:
            raise ValueError(f"review GGUF device substitution: {first}")
        actor = actor.replace(first, last)
    if "transcribe_run(" in actor or "import CTranscribe" in actor:
        raise ValueError("review native boundary")
    timeout = (SRC / "TranscriptionClient/TimeoutPolicy.swift").read_text()
    elapsed = timeout[timeout.index("extension ContinuousClock.Instant {"):].split("\n}", 1)[0] + "\n}"
    return (HERE / "Device.swift").read_text() + "\n" + actor + "\n" + elapsed


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-runtime-") as name:
        path = Path(name) / "Runtime.swift"
        path.write_text(isolate())
        binary = path.with_suffix("")
        subprocess.run(["swiftc", "-swift-version", "6", "-D", "JOT_GGUF", "-parse-as-library",
                        path, GGUF / "LongClip.swift", SRC / "Support/Log.swift", "-o", binary], check=True)
        subprocess.run([binary], check=True, timeout=60)
