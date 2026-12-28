"""Compile DictionaryView's actions with the real Swift store and replacement engine."""

from pathlib import Path
import subprocess
import tempfile

from verification.hud.mac import APP, CORE, block, once

HERE = Path(__file__).resolve().parent


def editor():
    view = (APP / "Windows/DictionaryView.swift").read_text()
    fields = view[view.index("    private let store ="):view.index("    var body:")]
    fields += view[view.index("    private enum Field:"):view.index("    private var addRow:")]
    fields = fields.replace("@State ", "").replace("@FocusState ", "")
    actions = view[view.index("    private func add()"):view.index("    private func showFeedback(")]
    for binding in ("Button(action: add)", "onSubmit: add", "onSubmit: { saveEdit(for: entry) }",
                    "Button(action: cancelEdit)", "List(filtered) { entry in"):
        if view.count(binding) != 1:
            raise ValueError(f"review editor binding {binding}")
    buttons = block(view, "    private func displayRow(").split("            Button {\n")[1:]
    if len(buttons) != 4:
        raise ValueError("review Dictionary row buttons")
    for name, button in zip(("star", "edit", "toggle", "remove"), buttons):
        body, end, _ = button.partition("            } label:")
        if not end:
            raise ValueError(f"review {name} action")
        actions += f"    func {name}(_ entry: DictionaryEntry) {{\n{body}    }}\n"
    driver = (HERE / "Editor.swift").read_text()
    return once(driver, "    /* bindings */", fields + block(view, "    private var filtered:") + "\n" + actions)


def run(tmp):
    store = (CORE / "Settings/DictionaryStore.swift").read_text()
    evidence = (CORE / "Learning/LearningStore.swift").read_text()
    store = once(store, "var defaults: UserDefaults { .standard }", "var defaults: UserDefaults { Fixture.defaults }")
    evidence = once(evidence, "defaults: UserDefaults = .standard", "defaults: UserDefaults = Fixture.defaults")
    if any(".standard" in line.split("//")[0] for line in (store + evidence).splitlines()):
        raise ValueError("review isolation of the Dictionary and learning suites")
    files = [CORE / "Learning/EditLearner.swift", CORE / "Support/Log.swift",
             CORE / "FormattingPipeline/ReplacementEngine.swift"]
    for name, source in [("DictionaryStore", store), ("LearningStore", evidence), ("Editor", editor())]:
        path = tmp / f"{name}.swift"
        path.write_text(source)
        files.append(path)
    binary = tmp / "Editor"
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", *files, "-o", binary], check=True)
    subprocess.run([binary], check=True, timeout=60)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-editor-") as directory:
        run(Path(directory))
