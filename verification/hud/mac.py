"""Compile the SwiftUI pill and controller decisions against a manual clock."""

from pathlib import Path
import subprocess
import sys
import tempfile

from verification.presentation.mac import MAC, method, notice_bindings
from verification.hud.controls import enumerate_edges
from verification.hud.notices import replay

HERE = Path(__file__).resolve().parent
APP = MAC / "App/Sources"
CORE = MAC / "JotCore/Sources"


def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"review HUD extraction: {old}")
    return text.replace(old, new)


def block(s, marker):
    if s.count(marker) != 1:
        raise ValueError(f"review declaration: {marker}")
    start = s.index(marker)
    return s[start:s.index("\n    }", start) + 6]


def controller():
    app = (APP / "DictationController.swift").read_text()
    decisions = ["transition", "handleOutcome", "setPill", "clearCorrection",
                 "microphoneIsHearing", "listeningPill", "restingPill", "showNotice", "showError",
                 "showLearned", "showBackgroundNotice", "drainDeferredPill", "undoLearned", "dismissAfter",
                 "startElapsedTimer", "stopElapsedTimer", "armSlowTimer", "clearSlowTimer"]
    s = "\n".join(method(app, name) for name in decisions)
    s += "\n" + block(app, "    private var pillIsResting:")
    s += "\n" + block(app, "    private static func undoLearnedNotice(")
    actions = app[app.index("        hud.model.onStop ="):app.index("        hud.model.onUndoLearned =")].splitlines()
    actions.append(next(line for line in app.splitlines() if "hud.model.onUndoLearned =" in line))
    for key in ["onStop", "onDotTap", "onUndoLearned"]:
        if sum("hud.model." + key in line for line in actions) != 1:
            raise ValueError("review HUD button wiring")
    s += "\n    func bind() {\n" + "\n".join(actions) + "\n" + notice_bindings(app) + "\n    }"
    hint = next(line for line in app.splitlines() if "self?.showNotice(hint, for:" in line)
    s += "\n    func coach(_ hint: String) { " + hint.strip().replace("self?.", "self.") + " }"
    # Drive the two publisher decisions without subscribing to real speech.
    hold = next(line for line in app.splitlines() if "self.correctionHoldUntil =" in line)
    start = app.index("                if text.isEmpty,", app.index("coordinator.$partialTranscript"))
    end = app.index("\n            }", start)
    s += "\n    func holdCorrection(_ hold: TimeInterval) { " + hold.strip() + " }"
    s += "\n    func preview(_ text: String) {\n" + app[start:end] + "\n    }"
    if s.count("Task { @MainActor [weak self] in") != 4 or s.count("try? await Task.sleep(") != 4:
        raise ValueError("review controller timers")
    s = s.replace("Task { @MainActor [weak self] in", "Alarm { [weak self] alarm in")
    s = s.replace("Task.isCancelled", "alarm.cancelled")
    s = once(s, "while !alarm.cancelled", "if !alarm.cancelled")
    s = s.replace("try? await Task.sleep(for:", "alarm.interval = (")
    if s.count("ContinuousClock.now") != 8:
        raise ValueError("review session clock reads")
    s = s.replace("ContinuousClock.now", "Clock.instant")
    s = s.replace("Date()", "Clock.now")
    s = once(s, "FirstBufferWatchdog.cueWaitsForAudio()", "headset")
    s = once(s, "SettingsStore().showIdleIndicator", "idleEnabled")
    s = once(s, "NSWorkspace.shared.frontmostApplication", "nil as NSRunningApplication?")
    return s


def view():
    s = (APP / "HUD/PillView.swift").read_text().replace("import JotCore", "")
    for marker, key in [('                        stopButton\n', 'stop'),
                        ('                        timer\n', 'locked timer'),
                        ('                        timer.transition(.opacity)', 'held timer'),
                        ('                        Text(Self.slowMessage)', 'slow'),
                        ('                            partialText\n', 'live'),
                        ('                            CorrectionView(segments: model.correction)', 'correction')]:
        s = once(s, marker, "                        let _ = Observed.parts.insert(\"" + key + "\")\n" + marker)
    s = once(s, '                    Text(message)\n                        .font',
             '                    Text(Observed.notice(message))\n                        .font')
    start = s.index(".accessibilityLabel(", s.index('Button("Undo")'))
    end = s.index("\n            }", start)
    label = s[start:end]
    s = once(s, label, label.replace(".accessibilityLabel(", ".accessibilityLabel(Observed.action(") + ")")
    s = once(s, 'Button("Undo") {\n                    model.onUndoLearned?()\n                }',
             'Button("Undo", action: Observed.observeUndo { model.onUndoLearned?() })')
    s = once(s, 'Button {\n            model.onStop?()\n        } label: {',
             'Button(action: Observed.observeStop { model.onStop?() }) {')
    if ".accessibilityElement(children: hasInteractiveControls ? .contain : .ignore)" not in s:
        raise ValueError("review VoiceOver grouping")
    return s + """
extension PillView {
    var probeTime: String { timerText }
    var probeLabel: String { accessibilityDescription }
    var interactive: Bool { hasInteractiveControls }
}
"""


def source():
    edits = (CORE / "Learning/EditLearningCoordinator.swift").read_text()
    learned = block(edits, "    public struct Learned:")
    undo = block(edits, "    public func undo(_ learned:")
    undo = once(undo, next(line for line in undo.splitlines() if "Log.learning.info(" in line), "")
    return ((HERE / "HUD.swift").read_text().replace("/* methods */", controller())
            .replace("/* learning */", learned + "\n" + undo))


def position():
    app = (APP / "HUD/PillHUDController.swift").read_text()
    if "width: 600, height: 96" not in app:
        raise ValueError("review panel bounds")
    methods = (block(app, "    func repositionToActiveScreen(") + "\n"
               + block(app, "    private static func screenOfFocusedWindow("))
    methods = once(methods, "NSWorkspace.shared.frontmostApplication?.processIdentifier", "Placement.pid")
    methods = once(methods, "CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]",
                   "Placement.windows")
    methods = once(methods, "NSEvent.mouseLocation", "Self.mouse")
    methods = once(methods, "NSScreen.main", "Self.screens.first")
    methods = methods.replace("NSScreen.screens", "Self.screens").replace("NSScreen?", "Screen?")
    for name, value in [("OwnerPID", "pid"), ("Layer", "layer"), ("Bounds", "box")]:
        methods = once(methods, f"kCGWindow{name} as String", f'"{value}"')
    return (HERE / "Screens.swift").read_text().replace("/* positioning */", methods)


def observation(frame):
    session = frame.session + ("+headset" if frame.waiting else "")
    return f"{session} {frame.display()} {frame.preview}"


def run(tmp):
    files = [APP / "DesignSystem/DesignTokens.swift", APP / "DesignSystem/MotionTokens.swift",
             CORE / "SessionCoordinator/DictationStateMachine.swift", CORE / "TranscriptionClient/TimeoutPolicy.swift",
             CORE / "Support/BoundedResult.swift", CORE / "AudioEngine/LevelSmoother.swift", CORE / "FormattingPipeline/TranscriptDiff.swift"]
    for name in ["PillModel", "WaveformView", "GeminiSweep", "CorrectionView"]:
        path = tmp / f"{name}.swift"
        path.write_text((APP / "HUD" / path.name).read_text().replace("import JotCore", ""))
        files.append(path)
    for name, body in [("PillView", view()), ("HUD", source()), ("Screens", position())]:
        path = tmp / f"{name}.swift"
        path.write_text(body)
        files.append(path)
    binary = tmp / "HUD"
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", *files, "-o", binary], check=True)
    _, edges, _ = enumerate_edges()
    cases = "".join(f"{trace} {observation(before)} {observation(after)}\n"
                    for before, trace, after in edges)
    notices = "\n".join(replay()) + "\n"
    result = subprocess.run([binary, "--notices"], input=notices, text=True, timeout=120).returncode
    if "--notices" in sys.argv:
        return result
    return subprocess.run([binary], input=cases, text=True, timeout=120).returncode or result


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-hud-mac-") as directory:
        raise SystemExit(run(Path(directory)))
