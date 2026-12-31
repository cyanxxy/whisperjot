"""Run Swift engine request builders against a buffered transport double."""

from pathlib import Path
import re
import subprocess
import tempfile

from verification.replies.cases import encode, failure, sessions
from verification.replies.check import classify
from verification.hud.mac import CORE, once, block

HERE = Path(__file__).resolve().parent
CLIENT = CORE / "TranscriptionClient"


def source():
    bodies = []
    # OpenRouterUpload now exposes the real encoder and form builder
    # separately from retries. Requests.swift submits that form directly.
    for name in ("Microsoft", "OpenAI", "ElevenLabs", "Grok"):
        engine = (CLIENT / f"Engines/{name}Engine.swift").read_text()
        start = engine.index("    public var modelID: String")
        end = engine.index("\n}", start)
        methods = engine[start:end].split("    public func validateKey(")[0]
        if methods.count("http.post(") != 1 or ".extractText(from: data)" not in methods:
            raise ValueError(f"review response dispatch: {name}")
        stop = methods.rindex("\n    }")
        methods = methods[:stop + 6]
        fields = re.findall(r"^    private (var selected\w+: (?:String|UUID)\?)$", engine, re.M)
        if len(fields) != (3 if name == "Microsoft" else 1):
            raise ValueError(f"review per-request fields: {name}")
        stored = "\n".join("    " + field for field in fields)
        bodies.append(f"""struct Buffered{name}: TranscriptionEngine {{
    let http: Destination
{stored}
    func clean() -> Bool {{ true }}
    func resource() -> String {{ "fixture" }}
{methods}
}}""")
    meta = (CLIENT / "Meta/MetaClient.swift").read_text()
    methods = block(meta, "    public func transcribe(\n")
    methods += "\n" + meta[meta.index("    static func requestSettings("):meta.index("\n}", meta.index("    static func requestSettings("))]
    bodies.append("struct BufferedMetaClient: Sendable {\n    let http: Destination\n" + methods + "\n}")
    adapter = meta[meta.index("public struct MetaEngine:"):]
    bodies.append(adapter.replace("public struct MetaEngine:", "struct BufferedMeta:").replace("MetaClient", "BufferedMetaClient"))
    body = once((HERE / "Requests.swift").read_text(), "/* engines */", "\n".join(bodies))
    if any(fragment in body for fragment in ("EngineHTTP(", "URLSession", "EngineHTTP.post(", ".get(")):
        raise ValueError("review transport boundary")
    return body


def run(tmp):
    source_file = tmp / "Requests.swift"
    source_file.write_text(source())
    binary = tmp / "requests"
    package = CORE.parent
    build = package / ".build/debug"
    libs = package / ".build/checkouts/FluidAudio/Sources"
    includes = [build, package / ".build/checkouts/GRDB.swift/Sources/GRDBSQLite",
                build / "include/CNemoTextProcessing", libs / "MachTaskSelfWrapper/include",
                libs / "FastClusterWrapper/include"]
    flags = [arg for path in includes for arg in ("-I", path)]
    # Swift driver Options.td, 2026-12-30. A GGUF build imports a framework
    # through JotCore, even though these tests only exercise cloud engines.
    if (build / "CTranscribe.framework").exists():
        flags.extend(["-F", build, "-framework", "CTranscribe", "-Xlinker", "-rpath", "-Xlinker", build])
    tiny = package.parent / "build/TinyASR.xcframework/macos-arm64"
    if (tiny / "libCTinyASR.a").exists():
        flags.extend(["-I", tiny / "Headers", "-L", tiny, "-lCTinyASR"])
    subprocess.run(["swiftc", "-parse-as-library", "-target", "arm64-apple-macos26.0", "-swift-version", "6",
                    *flags, source_file, "-L", build, "-lJotCore", "-lc++", "-lsqlite3", "-lz",
                    "-ltext_processing_rs", "-o", binary], check=True)
    lines = []
    for vendor, name, frames, script, _ in sessions():
        for status, data in script:
            kind, text = classify(vendor, data) if status == 200 else (failure(vendor, status), "")
            lines.append(f"{vendor} {name} {frames} {status} {encode(data)} {kind} {encode(text)}\n")
    return subprocess.run([binary, tmp], input="".join(lines), text=True, timeout=90).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-requests-") as directory:
        raise SystemExit(run(Path(directory)))
