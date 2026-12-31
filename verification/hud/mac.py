"""Compile the SwiftUI pill and controller decisions against a manual clock."""

from pathlib import Path
import json
import subprocess
import sys
import tempfile

from verification.presentation.mac import MAC, method, notice_bindings
from verification.dictation.check_lean import boolean, feedback, setup
from verification.hud.controls import enumerate_edges
from verification.hud.notices import replay
from verification.reliability.cases import NOTICES

HERE = Path(__file__).resolve().parent
APP = MAC / "App/Sources"
CORE = MAC / "JotCore/Sources"


def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"review Mac extraction: {old}")
    return text.replace(old, new)


def block(s, marker):
    if s.count(marker) != 1:
        raise ValueError(f"review declaration: {marker}")
    start = s.index(marker)
    return s[start:s.index("\n    }", start) + 6]


def controller():
    app = (APP / "DictationController.swift").read_text()
    decisions = ["refreshStatus", "refreshRestingPill", "recordServiceReply", "transition", "handleOutcome", "setPill", "clearCorrection",
                 "microphoneIsHearing", "listeningPill", "restingPill", "showNotice", "showError",
                 "showLearned", "showBackgroundNotice", "drainDeferredPill", "undoLearned", "dismissAfter",
                 "startElapsedTimer", "stopElapsedTimer", "armSlowTimer", "clearSlowTimer"]
    s = "\n".join(method(app, name) for name in decisions)
    s += "\n" + block(app, "    private static func copy(for failure:")
    s += "\n" + block(app, "    private static func retryNotice(")
    binding = "if let notice = Self.retryNotice(for: outcome, provider: selection.provider) {"
    if (app.count(binding) != 1 or app.count("guard let selection = DictationContext.chosenRetrySelection()") != 1
            or app.count("let outcome = await queue.retrySingle(record, selection: selection)") != 1):
        raise ValueError("review manual retry binding")
    call = app.split(binding)[1].split("\n", 2)[1].strip()
    if call != "self.showNotice(notice.message, for: notice.seconds, sound: notice.sound)":
        raise ValueError("review retry notification")
    s += "\n" + block(app, "    private var pillIsResting:")
    s += "\n" + block(app, "    private static func undoLearnedNotice(")
    actions = app[app.index("        hud.model.onStop ="):app.index("        hud.model.onUndoLearned =")].splitlines()
    actions.append(next(line for line in app.splitlines() if "hud.model.onUndoLearned =" in line))
    for key in ["onStop", "onDotTap", "onUndoLearned"]:
        if sum("hud.model." + key in line for line in actions) != 1:
            raise ValueError("review HUD button wiring")
    s += "\n    func bind() {\n" + "\n".join(actions) + "\n" + notice_bindings(app) + "\n    }"
    if app.count(".map { [weak coordinator] in ($0, coordinator?.activeProvider) }") != 1:
        raise ValueError("the event must carry its own provider through delayed HUD delivery")
    callbacks = []
    for key in ["queue.onServiceReply", "queue.mayRetryAutomatically", "coordinator.onServiceReply", "queue.onDrainBlocked"]:
        start = app.index(f"        {key} = ")
        callbacks.append(app[start:app.index("\n        }", start) + len("\n        }")])
    s += "\n    func bindServiceResults() {\n" + "\n".join(callbacks) + "\n    }"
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
    s = once(s, "coordinator.cueWaitsForAudio", "headset")
    s = once(s, "SettingsStore().showIdleIndicator", "idleEnabled")
    if any(token in s for token in ("NSWorkspace.shared.frontmostApplication", "RetentionPolicy", "activateEngine()")):
        raise ValueError("the HUD replay must not access the current foreground app, retention or event tap")
    return s


def view():
    s = (APP / "HUD/PillView.swift").read_text().replace("import JotCore", "")
    for marker, key in [('                        stopButton\n', 'stop'),
                        ('                        timer\n', 'locked timer'),
                        ('                        timer.transition(.opacity)', 'held timer'),
                        ('                        Text(Self.slowMessage)', 'slow'),
                        ('                            partialText\n', 'live'),
                        ('                            CorrectionView(segments: correction.segments)', 'correction')]:
        s = once(s, marker, "                        let _ = Observed.parts.insert(\"" + key + "\")\n" + marker)
    s = once(s, '                    Text(message)\n                        .font',
             '                    Text(Observed.notice(message))\n                        .font')
    s = once(s, '                Text(message)\n                    .font',
             '                Text(Observed.notice(message))\n                    .font')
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


def receipts():
    def problem(name):
        return "nil" if name == "clear" else "." + name

    def state(name):
        if name.startswith("recording"):
            return ".recording(locked: " + ("true" if name.endswith(":locked") else "false") + ")"
        tag, _, value = name.partition(":")
        return f".{tag}(.{value})" if value else "." + tag

    cases = [f'({state(row["state"])}, {problem(row["old"])}, "{row["receipt"]}", {problem(row["updated"])})'
             for row in feedback(set())]
    permissions = []
    for grant, active, mic, key, gap, read in setup(set()):
        access = "none" if grant == "denied" else grant
        expected = "." + gap if gap else "nil"
        permissions.append(f"(.{access}, {boolean(active)}, {boolean(mic)}, {boolean(key)}, {expected}, {int(read)})")
    driver = once((HERE / "Receipts.swift").read_text(), "/* cases */", ",\n".join(cases))
    driver = once(driver, "/* permissions */", ",\n".join(permissions))
    service = (CORE / "Settings/ServiceMonitor.swift").read_text()
    types = service[service.index("public struct ServiceRequest:"):service.index("/// Follows the chosen service:")]
    results = [block(service, "    public func " + name + "(") for name in ["record", "visibleProblem", "isCurrent", "permitsAutomaticRetry"]]
    driver = once(driver, "/* service types */", types)
    driver = once(driver, "/* service results */", "@discardableResult\n" + "\n".join(results))
    retry = (CORE / "HistoryStore/RetryQueue.swift").read_text()
    driver = once(driver, "/* outcomes */", block(retry, "    public enum RetryOutcome:"))
    notices = []
    for outcome, message, phrase, seconds in NOTICES:
        name, _, has_text = outcome.partition(" ")
        value = f".{name}(hasText: {has_text})" if has_text else "." + name
        hint = json.dumps(phrase) if phrase else "nil"
        notices.append(f"({value}, {hint}, {seconds}, {boolean(message == 'saved')})")
    return once(driver, "/* retry cases */", ",\n".join(notices))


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
             CORE / "SessionCoordinator/MenuBarStatus.swift", CORE / "HotkeyEngine/HotkeySessionSync.swift",
             CORE / "SessionCoordinator/DictationStateMachine.swift", CORE / "TranscriptionClient/TimeoutPolicy.swift",
             CORE / "Support/BoundedResult.swift", CORE / "AudioEngine/LevelSmoother.swift", CORE / "FormattingPipeline/TranscriptDiff.swift"]
    for name in ["PillModel", "WaveformView", "GeminiSweep", "CorrectionView"]:
        path = tmp / f"{name}.swift"
        body = (APP / "HUD" / path.name).read_text().replace("import JotCore", "")
        if name == "WaveformView":
            # Use a fixed phase without changing the Mac's motion preferences.
            body = once(body, r"@Environment(\.accessibilityReduceMotion) private var reduceMotion",
                        "var reduceMotion = false\n    var sampleTime: TimeInterval?")
            body = once(body, "let t = timeline.date", "let t = sampleTime ?? timeline.date")
        path.write_text(body)
        files.append(path)
    for name, body in [("PillView", view()), ("HUD", source() + "\n" + receipts()), ("Screens", position())]:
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
