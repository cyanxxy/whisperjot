"""Compile the live setting bindings, router and sweep using isolated defaults."""

from pathlib import Path
import subprocess
import tempfile

from verification.capture.probe import between
from verification.hud.mac import APP, CORE, block, once

HERE = Path(__file__).resolve().parent


def source():
    store = (CORE / "Settings/SettingsStore.swift").read_text()
    store = (store[:store.index("    private static func trimmed")]
             + between(store, '    public var doubleTapLockEnabled:', '    /// The languages the user dictates')
             + between(store, '    public var experimentalNoiseHandling:', '    /// Which GGUF model')
             + between(store, '    public var parakeetVocabularyBoosting:', '    /// Language override for Apple Speech')
             + between(store, '    public var speechGate:', '    /// Stream audio while speaking')
             + between(store, '    public var learnFromEdits:', '    public func setUseScreenContext(')
             + next(line for line in store.splitlines() if 'public func setUseScreenContext(' in line) + '\n'
             + store[store.index('    public var audioRetentionDays:'):])
    store = once(store, "UserDefaults { .standard }", "UserDefaults { isolatedDefaults() }")
    ui = (APP / "DesignSystem/SharedControls.swift").read_text()
    login = between(ui, "@MainActor\n@Observable\nfinal class LoginItem", "/// Multiline caption")
    if "import ServiceManagement" in login or "import ServiceManagement" in (HERE / "Preferences.swift").read_text():
        raise ValueError("the login item replay must use the local spy")
    ui = (between(ui, "@MainActor\n@Observable\nfinal class ObservableSettings", "    var liveTranscription: Bool")
          + block(ui, "    var audioRetentionDays:") + "\n"
          + between(ui, "    var parakeetVocabularyBoosting:", "    var ggufModelID:") + "}\n")
    ui = once(ui, "Task.detached(priority: .utility) {", "Sweeps.pending.append {")
    app = (APP / "DictationController.swift").read_text()
    controller = block(app, "    func applyHotkeySettings()")
    tap = (CORE / "HotkeyEngine/EventTapEngine.swift").read_text()
    for part in ["$0.setKey(newKey,", "router.doubleTapLockEnabled = enabled"]:
        if part not in tap:
            raise ValueError(f"review hotkey binding: {part}")
    meta = (CORE / "HistoryStore/SessionMeta.swift").read_text()
    meta = once(meta, between(meta, "    /// Whether a background retry may send", "    /// What the shape of this file"), "")
    policy = (CORE / "HistoryStore/RetentionPolicy.swift").read_text().split("extension HistoryStore {")[0]
    return (store + ui + login + meta + policy + (HERE / "Preferences.swift").read_text()
            .replace("/* controller */", controller))


def run(tmp):
    body = tmp / "Preferences.swift"
    body.write_text(source())
    binary = tmp / "preferences"
    inputs = [CORE / "HotkeyEngine" / (name + ".swift") for name in
              ("HotkeyKey", "HotkeyIntent", "HotkeyProcessor", "HotkeyRouter")]
    inputs += [CORE / "Support/FileLayout.swift", CORE / "Support/Log.swift"]
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", *inputs, body, "-o", binary], check=True)
    return subprocess.run([binary, tmp], timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-settings-mac-") as directory:
        raise SystemExit(run(Path(directory)))
