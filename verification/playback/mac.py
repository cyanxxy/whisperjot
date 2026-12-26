"""Compile the History player and offscreen SwiftUI audio control with a silent device."""

from pathlib import Path
import subprocess
import tempfile

from verification.capture.probe import between
from verification.hud.mac import APP, CORE, block, once
from verification.playback.model import explore

HERE = Path(__file__).resolve().parent


def source():
    view = (APP / "Windows/HistoryWindow.swift").read_text()
    player = view[view.index("@MainActor\n@Observable\nprivate final class AudioClipPlayer"):]
    native = once(player, "class AudioClipPlayer:", "class DecoderPlayer:")
    native = once(native, "if next.play() {", "if Silent.accept(next) {")
    native = once(native, "Task { @MainActor in",
                  "Task { @MainActor in\n            defer { Silent.completed = true }")
    if ".play()" in native:
        raise ValueError("unexpected call to an audio device")
    player = once(player, "NSObject, AVAudioPlayerDelegate", "NSObject").replace("AVAudioPlayer", "Device")
    player = once(player, "Task { @MainActor in", "Mailbox.post { @MainActor in")
    if player.count("next.play()") != 1 or "Device(contentsOf: url)" not in player:
        raise ValueError("review silent playback substitution")
    button = block(view, "    private var audioButton:")
    button = once(button, "            Button {", "            Button(action: Controls.capture {")
    button = once(button, "            } label: {", "            }) {")
    button = once(button, 'Label(audioPlayer.isPlaying ? "Stop" : "Play Audio",',
                  'Label(Controls.title(audioPlayer.isPlaying ? "Stop" : "Play Audio"),')
    button = once(button, 'Text("Audio removed by retention policy")',
                  'Text(Controls.title("Audio removed by retention policy"))')
    if view.count("                audioButton\n") != 1:
        raise ValueError("review audio control visibility")
    actions = []
    for name, signature in [("leave", ".onDisappear { audioPlayer."), ("switchRow", ".onChange(of: record.id) { audioPlayer.")]:
        if view.count(signature) != 1:
            raise ValueError("review sheet playback lifetime")
        action = view.split(signature)[1].split("}", 1)[0].strip()
        actions.append(f"func {name}() {{ audioPlayer.{action} }}")
    meta = (CORE / "HistoryStore/SessionMeta.swift").read_text()
    meta = once(meta, between(meta, "    /// Whether a background retry may send", "    /// What the shape of this file"), "")
    policy = (CORE / "HistoryStore/RetentionPolicy.swift").read_text().split("extension HistoryStore {")[0]
    store = (CORE / "HistoryStore/HistoryStore.swift").read_text()
    removal = between(store, "    private static func removedRoot(", "    public func reindex(recordingsRoot:")
    delete = between(view, "                onDelete: {", "\n                }\n            )\n        }\n    }\n\n    // MARK: - Header")
    delete = delete.split("\n", 1)[1]
    delete_method = block(view, "    private func delete(_ selection:")
    delete_method = once(delete_method, "selection: [DictationRecord]", "selection: [Item]")
    if "Button(role: .destructive) { onDelete() }" not in view or "detailRecord = nil" not in delete:
        raise ValueError("review the delete callback")
    code = (HERE / "Playback.swift").read_text()
    code = once(code, "/* player */", player + "\n" + native)
    code = once(code, "/* button */", button + "\n" + "\n".join(actions))
    code = once(code, "/* removal */", removal + delete_method)
    code = once(code, "/* delete action */", delete)
    return meta + policy + code


def run(tmp):
    body = tmp / "Playback.swift"
    body.write_text(source())
    binary = tmp / "playback"
    files = [body, APP / "DesignSystem/DesignTokens.swift", CORE / "Support/FileLayout.swift", CORE / "Support/Log.swift"]
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", *files, "-o", binary], check=True)
    _, cases, _ = explore()
    scripts = "".join(" ".join(map(str, case)) + "\n" for case in cases)
    return subprocess.run([binary, tmp], input=scripts, text=True, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-playback-") as directory:
        raise SystemExit(run(Path(directory)))
