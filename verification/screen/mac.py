"""Compile the shipping reader and chunk loop against in-memory fixtures."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
LEARNING = HERE.parents[1] / "macos/JotCore/Sources/Learning"


def source():
    reader = (LEARNING / "ScreenTextReader.swift").read_text()
    reader = reader[reader.index("public struct ScreenTextReader:"):]
    vocab = (LEARNING / "ScreenVocabulary.swift").read_text()
    method = "    public static func collectTerms("
    if vocab.count(method) != 1 or reader.count("func read(pid:") != 1:
        raise ValueError("review the screen collection seam")
    begin = vocab.index(method)
    method = vocab[begin:vocab.index("\n    }", begin) + 6]
    if method.count("Log.learning.info(") != 1:
        raise ValueError("review the logging call")
    method = "\n".join(line for line in method.splitlines() if "Log.learning.info(" not in line)
    cap, = [line for line in vocab.splitlines() if "public static let maxTerms =" in line]
    return ((HERE / "Reader.swift").read_text()
            .replace("/* reader */", reader)
            .replace("/* collect */", cap + "\n" + method))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-screen-probe-") as directory:
        path = Path(directory) / "Reader.swift"
        path.write_text(source())
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", path.with_suffix("")], check=True)
        raise SystemExit(subprocess.run([path.with_suffix("")], check=False).returncode)
