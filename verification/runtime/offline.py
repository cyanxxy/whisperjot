"""Replay the Mac model loader calls without linking model or download code."""

from pathlib import Path
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1] / "macos/JotCore/Sources"
CLIENT = SRC / "TranscriptionClient"
ENGINES = CLIENT / "Engines"


def once(text, pattern):
    match, = re.findall(pattern, text, flags=re.MULTILINE)
    return match


def loader(text):
    # Older builds called the dependency directly. The same spy must see
    # their recovery downloads when used as a regression control.
    if "static func loadInstalled(" not in text:
        return ""
    return once(text, r"^    static func loadInstalled\([\s\S]*?^    }")


def source():
    asr = (ENGINES / "ParakeetEngine.swift").read_text()
    ctc = (ENGINES / "ParakeetVocabulary.swift").read_text()
    live = (ENGINES / "ParakeetLiveTranscriber.swift").read_text()
    vad = (CLIENT / "SpeechGate.swift").read_text()
    snippets = {
        "asr-loader": loader(asr), "ctc-loader": loader(ctc),
        "asr-call": once(asr, r"^ +let models = try (?:await )?(?:ParakeetModel|AsrModels)\.load.*"),
        "ctc-call": once(ctc, r"^ +let loaded = try await (?:Self|CtcModels)\.load.*"),
        "live": once(live, r"^        if ParakeetVocabulary\.shouldBoost\([\s\S]*?(?=^        return manager)"),
        "vad-gate": once(vad, r"^ +guard Self\.isInstalled\(at: modelDirectory\) else \{ return nil }"),
        "vad": once(vad, r"^        let model = try await MLModel\.load\(.*\n        let manager = VadManager\(.*"),
        "asr-install": once(asr, r"try await AsrModels\.download\(.*"),
        "ctc-install": once(ctc, r"_ = try await CtcModels\.download\([\s\S]*?^        \)"),
        "vad-install": once(vad, r"try await ModelHub\.download\(.*"),
    }
    joined = "\n".join(snippets.values())
    # Don't silently overlook a second download, a different constructor
    # or an attempt to switch the global registry during another request.
    calls = r"\b(?:AsrModels|CtcModels|ModelHub|MLModel)\.(?:load\w*|download\w*|fetch\w*)\s*\("
    if sorted(re.findall(calls, joined)) != sorted(re.findall(calls, "\n".join([asr, ctc, live, vad]))):
        raise ValueError("review all FluidAudio loader call sites")
    if "ModelHub.offlineMode" in asr + ctc + live + vad or re.search(r"URLSession|https?://|^import ", joined, re.M):
        raise ValueError("unexpected network or import in isolated loaders")
    code = (HERE / "Offline.swift").read_text()
    for key, fragment in snippets.items():
        code = code.replace("/* " + key + " */", fragment)
    return code


def verify():
    code = source()
    controls = [
        (r"AsrModels\.loadLocal\(", "AsrModels.load(", "fetch v3"),
        (r"CtcModels\.loadDirect\(", "CtcModels.load(", "fetch ctc110m"),
        (r"AsrModels\.modelsExist\([^\n)]*\)", "true", "unsafe load"),
        (r"CtcModels\.modelsExist\([^\n)]*\)", "true", "unsafe load"),
        (r"Self\.isInstalled\(at: modelDirectory\)", "true", "Mismatch vad missingWeight"),
        (r"!FileManager\.default\.fileExists\(atPath: .*ctcHeadFile\).path\)", "true", "unchecked head"),
        (r"Log\.transcription\.error\(.*\)", "throw error", "Mismatch ctc110m badTokenizer"),
    ]
    with tempfile.TemporaryDirectory(prefix="jot-offline-") as directory:
        path = Path(directory) / "Models.swift"

        def replay(program):
            path.write_text(program)
            binary = path.with_suffix("")
            subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path,
                            SRC / "Support/Log.swift", "-o", binary], check=True)
            return subprocess.run([binary], cwd=directory, text=True, stdout=subprocess.PIPE, timeout=15)

        original = replay(code)
        print(original.stdout, end="")
        original.check_returncode()
        for pattern, replacement, witness in controls:
            mutation, count = re.subn(pattern, replacement, code)
            if count != 1:
                raise ValueError(f"review mutation site {pattern}")
            result = replay(mutation)
            if result.returncode != 1 or witness not in result.stdout:
                raise RuntimeError(f"missing counterexample for {pattern}: {result.stdout}")
        print(f"Detected {len(controls)} offline loader regressions")


if __name__ == "__main__":
    verify()
