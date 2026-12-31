"""The app target has no tests, so check that it passes the choice the tests exercise."""

from pathlib import Path
import re

APP = Path(__file__).resolve().parents[2] / "macos/App/Sources"


def problems(controller, settings, setup):
    found = []
    for name in ("DictationCoordinator", "RecoveryScanner", "RetryQueue"):
        calls = re.findall(r"= " + name + r"\((.*?)\n        \)", controller, re.S)
        if len(calls) != 1 or "currentProvider: SettingsStore.chosenProvider" not in calls[0]:
            found.append(f"{name} does not use the chosen service")
    for text, reason in (("DictationContext.chosenRetrySelection()", "Retry does not use the chosen service"),
                         ("services.settingChanged(key, account: account, problem: &keyProblem)", "changes bypass ServiceMonitor"),
                         ("services.languageChecked(problem: &self.keyProblem)", "language answers bypass ServiceMonitor"),
                         ("private var serviceReady: Bool { services.isReady }", "the menu has its own readiness"),
                         ("queue.onServiceReply = { [weak self] request, reply in", "Retry lost its request identity"),
                         ("scanner.onServiceReply = queue.onServiceReply", "recovery bypasses service diagnosis"),
                         ("services.permitsAutomaticRetry(for: provider, held: self.keyProblem)", "pending trigger ignores a refusal"),
                         ("queue.onDrainBlocked = { [weak self] request, error in", "queue notice lost its request"),
                         ("services.record(reply, for: request, problem: &keyProblem)", "a reply lost its request identity"),
                         ("services.visibleProblem(keyProblem)", "a queued selection can expose a different service's problem"),
                         ("self?.transition(to: state, provider: provider)", "an error notice lost its service")):
        if text not in controller:
            found.append(reason)
    if controller.count("recordServiceReply(reply, for: request)") != 2:
        found.append("both foreground and saved requests must report failures and successes")
    states = controller.split("coordinator.$state", 1)[-1].split(".store(in:", 1)[0]
    snapshot = "coordinator?.activeProvider"
    delay = ".receive(on: DispatchQueue.main)"
    if snapshot not in states or delay not in states or states.index(snapshot) > states.index(delay):
        found.append("the service is read after the HUD delivery delay")
    if "if serviceReady, onboardingWindow == nil {" not in controller:
        found.append("a saved key can start the shortcut on any setup screen")
    if "selectedProvider" in controller or "manualRetrySelection" in controller:
        found.append("the controller reads the picker default")
    for name, window in (("Settings", settings), ("setup", setup)):
        if window.count("CredentialSave(draft)") != 1:
            found.append(f"{name} does not save through CredentialSave")
        if re.search(r"saveAPIKey|setMicrosoftResource\(", window):
            found.append(f"{name} stores half a pair itself")
    return found


def main():
    paths = ("DictationController.swift", "Windows/SettingsWindow.swift", "Windows/OnboardingService.swift")
    sources = [(APP / path).read_text() for path in paths]
    if found := problems(*sources):
        raise SystemExit("FAIL selection wiring: " + "; ".join(found))
    # Controls: 0.3.5 left out the argument and stored the resource on blur.
    argument = "currentProvider: SettingsStore.chosenProvider"
    for i in range(sources[0].count(argument)):
        parts = sources[0].split(argument)
        broken = argument.join(parts[:i + 1]) + argument.join(parts[i + 1:])
        if not problems(broken, *sources[1:]):
            raise AssertionError("missed a component using the picker default")
    if not problems(sources[0], sources[1] + "rawSettings.setMicrosoftResource(resource)", sources[2]):
        raise AssertionError("missed a resource stored without its key")
    for required in ("queue.onServiceReply", "scanner.onServiceReply", "services.permitsAutomaticRetry(",
                     "services.record(reply", "recordServiceReply(reply", "coordinator?.activeProvider"):
        if not problems(sources[0].replace(required, "removed"), *sources[1:]):
            raise AssertionError(f"missed a late result without {required}")
    print("PASS selection wiring: recording, recovery, queue, Retry, menu and both windows")


if __name__ == "__main__":
    main()
