"""Extract the History detail save action and its local display rules."""

from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / "macos/App/Sources"


def source():
    view = (APP / "Windows/HistoryWindow.swift").read_text()
    controller = (APP / "DictationController.swift").read_text()
    sheet = view.split("private struct RecordDetailSheet: View {")[1]
    if (sheet.count('Button("Save") {') != 1
            or sheet.count("let onSave: (_ original: String, _ fixed: String) -> Bool") != 1
            or view.count("onSave: { original, fixed in onCorrect(record, original, fixed) }") != 1
            or controller.count("guard self.historyStore?.updateTranscript(of: record, to: text) == true else") != 1):
        raise ValueError("review correction callback and failure handling")
    start = controller.index("onCorrect: { [weak self] record, original, text in")
    end = controller.index("\n                },", start)
    callback = controller[start:end].removeprefix("onCorrect: ") + "\n        }"
    action = sheet.split('Button("Save") {')[1].split("\n                    }", 1)[0]
    methods = sheet[sheet.index("    private func startEditing()"):sheet.index("    @ViewBuilder\n    private var audioButton")]
    refresh = sheet.split(".onChange(of: record) {")[1].split("}", 1)[0]
    if methods.count("savedText") != 2 or action.count("onSave(") != 1:
        raise ValueError("review detail display state")
    return ((HERE / "Sheet.swift").read_text()
            .replace("/* refresh */", refresh)
            .replace("/* callback */", callback)
            .replace("/* methods */", methods.replace("private func startEditing()", "private mutating func startEditing()"))
            .replace("/* action */", action))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-edit-") as directory:
        path = Path(directory) / "Sheet.swift"
        path.write_text(source())
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", path.with_suffix("")], check=True)
        subprocess.run([path.with_suffix("")], check=True)
