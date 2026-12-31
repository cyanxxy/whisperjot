"""Compile the History save and replacement actions against an isolated store."""

from pathlib import Path
import re
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
MAC = HERE.parents[1] / "macos"
APP = MAC / "App/Sources"


def source():
    view = (APP / "Windows/HistoryWindow.swift").read_text()
    controller = (APP / "DictationController.swift").read_text()
    settings = (APP / "Windows/SettingsWindow.swift").read_text()
    start = settings.index("    func show(section: MainSection) {")
    show = settings[start:settings.index("\n    }", start) + len("\n    }")]
    core = (MAC / "JotCore/Sources/HistoryStore/HistoryActions.swift").read_text()
    sheet = view.split("private struct RecordDetailSheet: View {")[1]
    # Evaluate the production conditions in the same replay as the actions.
    # Both dismissing and deleting must remain unavailable throughout an edit.
    delete, = re.findall(r'if (.+) \{\n +Button\(role: \.destructive\) \{ onDelete\(\) \}', sheet)
    done, = re.findall(r'if (.+) \{\s+Divider\(\)\s+details\s+HStack \{\s+Spacer\(\)\s+Button\("Done"\)', sheet)
    blocked, = re.findall(r'\.interactiveDismissDisabled\((.+)\)', sheet)
    if (view.count("onSave: onCorrect,") != 1
            or sheet.count("dismiss()") != 1 or sheet.count("onDelete()") != 1
            or sheet.count('Text("Your draft")') != 1 or sheet.count('Text("New text in History")') != 1
            or sheet.count('.accessibilityLabel("Your draft")') != 1
            or sheet.count(".keyboardShortcut(.cancelAction)") != 1
            or sheet.count("Text(latest.displayText)") != 1
            or sheet.count("if editor.conflict == nil") != 1
            or view.count("discardSelection = attention") != 1
            or view.count("presenting: discardSelection) { selected in") != 1
            or view.count("store.discardAttention(selected, sparing: activeSessionFolder())") != 1
            or view.index(".confirmationDialog(") > view.index("private var recordList:")):
        raise ValueError("review correction and discard bindings")
    start = controller.index("onCorrect: { [weak self] record, original, text in")
    end = controller.index("\n                },", start)
    callback = controller[start:end].removeprefix("onCorrect: ") + "\n        }"
    comparison = core[core.index("    func belongs("):core.index("    func sameAttentionRow(")]
    editor = core[core.index("public enum HistoryCorrection:"):]
    methods = sheet[sheet.index("    private var shown:"):sheet.index("    @ViewBuilder\n    private var audioButton")]
    code = ((HERE / "Sheet.swift").read_text()
            .replace("/* show */", show)
            .replace("/* comparison */", comparison)
            .replace("/* editor */", editor)
            .replace("/* callback */", callback)
            .replace("/* delete */", delete)
            .replace("/* done */", done)
            .replace("/* blocked */", blocked)
            .replace("/* methods */", methods))
    for label, marker in [("Save", 'Button("Save") { '), ("Keep", 'Button("Keep my draft") { '),
                          ("Restart", 'Button("Start from the new text") { '), ("Cancel", 'Button("Cancel") { '),
                          ("Refresh", ".onChange(of: record) { ")]:
        if sheet.count(marker) != 1:
            raise ValueError(f"review editor action {label}")
        code = code.replace(f"/* {label} */", sheet.split(marker)[1].split(" }", 1)[0])
    return code


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-edit-") as directory:
        path = Path(directory) / "Sheet.swift"
        path.write_text(source())
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", path.with_suffix("")], check=True)
        subprocess.run([path.with_suffix("")], check=True)
