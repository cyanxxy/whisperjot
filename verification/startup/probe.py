"""Compile offline launch probes in a disposable directory on macOS."""

import json
import plistlib
from pathlib import Path
import subprocess
import tempfile

if __package__:
    from . import bounds
else:
    import bounds

HERE = Path(__file__).resolve().parent
MAC = HERE.parents[1] / "macos"
SUPPORT = MAC / "JotCore/Sources/Support"
APP = MAC / "App/Sources"


def compile_swift(*args):
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", *args], check=True)


def module(tmp, name, *sources):
    obj = tmp / f"{name}.o"
    compile_swift("-whole-module-optimization", "-emit-module", "-emit-module-path",
                  tmp / f"{name}.swiftmodule", "-emit-object", "-module-name", name,
                  *sources, "-o", obj)
    return obj


def check_updater(tmp, core):
    # XcodeGen 2.49.1 DumpCommand and Python plistlib (checked 2026-12-26).
    # Inspect the resolved settings without importing release environment values.
    resolved = tmp / "project.json"
    subprocess.run(["xcodegen", "dump", "--spec", MAC / "project.yml", "--no-env", "--type",
                    "json", "--quiet", "--file", resolved], check=True)
    spec = json.loads(resolved.read_text())
    target = spec["targets"]["Jot"]
    settings = target["settings"]["base"]
    release = target["settings"]["configs"]["Release"]
    if (release.get("ENABLE_HARDENED_RUNTIME") is not True
            or release.get("CODE_SIGN_INJECT_BASE_ENTITLEMENTS") is not False):
        raise ValueError("Release needs hardened runtime without injected debug entitlements")
    props = target["info"]["properties"]
    plist = plistlib.loads((MAC / target["info"]["path"]).read_bytes())
    purpose = props.get("NSMicrophoneUsageDescription", "")
    if not purpose.strip() or plist.get("NSMicrophoneUsageDescription") != purpose:
        raise ValueError("the microphone prompt must match project.yml and explain why access is needed")
    if spec["packages"]["Sparkle"]["exactVersion"] != "2.10.1":
        raise ValueError("review the Sparkle test double against the new version")
    if any(settings[key] != "" for key in ("JOT_UPDATE_FEED_URL", "JOT_UPDATE_PUBLIC_KEY")):
        raise ValueError("source builds must default to no updater")
    for source in (props, plist):
        if (source.get("SUEnableAutomaticChecks") is not False
                or source.get("SUFeedURL") != "$(JOT_UPDATE_FEED_URL)"
                or source.get("SUPublicEDKey") != "$(JOT_UPDATE_PUBLIC_KEY)"):
            raise ValueError("review the updater configuration in project.yml and Info.plist")

    sparkle = module(tmp, "Sparkle", HERE / "Sparkle.swift")
    executable = tmp / "Updater"
    compile_swift("-I", tmp, APP / "AppUpdater.swift", HERE / "UpdaterProbe.swift", core, sparkle,
                  "-o", executable)
    # A separate process per case gives Bundle.main and AppUpdater.shared a
    # fresh configuration. The test binary links the local spy, never Sparkle.
    for index, (url, key, expected) in enumerate([
        ("", "", "disabled"), ("", "sample", "disabled"),
        ("https://example.invalid/feed", "", "disabled"),
        ("http://example.invalid/feed", "sample", "disabled"),
        ("https://example.invalid/feed", "sample", "enabled"),
    ]):
        contents = tmp / f"case{index}.app/Contents"
        (contents / "MacOS").mkdir(parents=True)
        binary = contents / "MacOS/Updater"
        binary.write_bytes(executable.read_bytes())
        binary.chmod(0o700)
        info = dict(CFBundleExecutable="Updater", CFBundlePackageType="APPL",
                    CFBundleIdentifier=f"test.offline.case{index}", SUFeedURL=url, SUPublicEDKey=key,
                    SUEnableAutomaticChecks=plist["SUEnableAutomaticChecks"])
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        for choice in ("none", "off", "on"):
            subprocess.run([binary, expected, choice], check=True, cwd=tmp)
    print("PASS updater: source configuration, 15 bundle/choice combinations and 60 reminder transitions", flush=True)


def practice_source(screen, controller):
    # Compile the actual receipt lookup and display decision, substituting
    # only a fixture row and an explicit firing of the delayed hint.
    status = (MAC / "JotCore/Sources/HistoryStore/SessionMeta.swift").read_text()
    start = status.index("    public enum Status:")
    status = status[start:status.index("\n    }", start) + 6]
    for part in ["try historyStore?.record(id: id)", "coordinator.onSessionBegan = { [weak attempt]",
                 "self.coordinator.onSessionBegan = nil", "attempt?.started(id: id, target: target)"]:
        if controller.count(part) != 1:
            raise ValueError(f"review practice lifetime: {part}")
    for part in [".onAppear { attempt.reset() }", ".onDisappear { attempt.leave() }",
                 ".task(id: attempt.pendingHint)", ".onChange(of: text) { _, _ in checkAttempt() }",
                 ".gtHistoryDidChange", "guard let id = attempt.pendingHint"]:
        if screen.count(part) != 1:
            raise ValueError(f"review practice binding: {part}")
    types = screen[screen.index("    private enum Practice:"):screen.index("    let onNext:", screen.index("struct TryItScreen:"))]
    start = screen.index("    private func checkAttempt()")
    update = screen[start:screen.index("\n    }", start) + 6]
    start = screen.index("        guard !Task.isCancelled, attempt.stillUnplaced(id)")
    hint = "    private func reportIfStillUnplaced(_ id: UUID) {\n" + screen[start:screen.index("\n    }", start) + 6]
    driver = (HERE / "PracticeProbe.swift").read_text()
    return ((SUPPORT / "PracticeAttempt.swift").read_text() + "\n" + driver.replace("/* statuses */", status)
            .replace("/* practice types */", types).replace("/* update */", update).replace("/* hint */", hint))


def check_setup(tmp, core):
    controller = (APP / "DictationController.swift").read_text()
    delegate = (APP / "AppDelegate.swift").read_text()
    menu = (APP / "StatusItem/StatusItemController.swift").read_text()
    if ('action: #selector(runSetup)' not in menu or 'func runSetup() { onRunSetup() }' not in menu
            or 'onRunSetup: { [weak controller] in controller?.presentOnboarding(resuming: false) }' not in delegate
            or 'presentOnboarding(at: resuming ? OnboardingPolicy.savedStep() : .welcome)' not in controller):
        raise ValueError("review the manual setup action")
    for part in ["guard self.engine.accepts(event) else { continue }",
                 "if state.isTerminal { resumeSetupAtRest() }",
                 "self?.checkSetupShortcut(from: step, retry: retry)"]:
        if controller.count(part) != 1:
            raise ValueError(f"review shortcut lifetime: {part}")
    if controller.index("self.engine.accepts(event)") > controller.index("self.coordinator.handle(intent, press: press)"):
        raise ValueError("the tap generation must be checked before processing queued input")
    start = controller.index("        let newInstallation = OnboardingPolicy.recordInstallation(")
    launch = controller[start:controller.index("        if FnUsageAdvisor.karabinerIsPresent()", start)]
    launch = launch.replace("        #endif", "").replace(
        "at: Bundle.main.bundleURL, build: Bundle.main.buildNumber",
        "at: bundle, build: build, in: preferences").replace("OnboardingPolicy.savedStep()", "OnboardingPolicy.savedStep(in: preferences)")
    if "Bundle.main" in launch or launch.count("preferences") != 2:
        raise ValueError("review isolated installation and preferences")
    reopen = controller[controller.index("    private var needsOnboarding:"):controller.index("    func start()")]
    start = delegate.index("    func applicationShouldHandleReopen(")
    reopen += delegate[start:delegate.index("\n    }", start) + 6].replace("_ sender: NSApplication", "_ sender: Void")
    probe = (HERE / "SetupProbe.swift").read_text().replace("/* launch */", launch).replace("/* reopen */", reopen)
    start = controller.index("    private func recheckPermissions(")
    checks = controller[start:controller.index("    /// The menu's setup item:", start)]
    checks = "\n".join(line for line in checks.splitlines() if "Log.hotkey." not in line)
    probe = probe.replace("/* permission checks */", checks)
    def method(name):
        start = controller.index(f"func {name}(")
        return controller[start:controller.index("\n    }", start) + 6]
    activation = method("activateEngine")
    activation = "\n".join(line for line in activation.splitlines() if "Log.hotkey." not in line)
    activation = activation.replace("Task { @MainActor in PasteInserter.warmKeyboardLayout() }", "")
    if "PasteInserter" in activation or "Task {" in activation:
        raise ValueError("review shortcut activation side effects")
    admission = "shortcutBackoff.permitsStart(canPost: AccessibilityTrust.canPostEvents)"
    if activation.count(admission) != 1 or activation.count("shortcutBackoff.timedOut()") != 1:
        raise ValueError("review shortcut backoff clock")
    activation = activation.replace(admission, admission[:-1] + ", now: clock)")
    activation = activation.replace("shortcutBackoff.timedOut()", "shortcutBackoff.timedOut(at: clock)")
    probe = probe.replace("/* activate */", activation).replace("/* microphone menu */", method("selectMicrophone"))
    screen = (APP / "Windows/OnboardingPractice.swift").read_text()
    window = (APP / "Windows/OnboardingWindow.swift").read_text()
    for part in ["layout.currentStep = next.current", "watch.run(dictationKeyLive: dictationKeyLive, screen: screen)",
                 "watch.refresh(dictationKeyLive: dictationKeyLive, screen: screen)"]:
        if window.count(part) != 1:
            raise ValueError(f"review shortcut setup binding: {part}")
    start = screen.index("    func refresh(dictationKeyLive:")
    refresh = screen[start:screen.index("\n    }", start) + 6]
    probe = probe.replace("/* refresh */", refresh)
    policy = (SUPPORT / "OnboardingPolicy.swift").read_text()
    probe += "\n" + practice_source(screen, controller)
    source = tmp / "Setup.swift"
    source.write_text("import JotCore\n" + policy + "\n" + probe)
    binary = tmp / "Setup"
    compile_swift("-default-isolation", "MainActor", "-I", tmp, source, core, "-o", binary)
    cases = bounds.run(tmp)
    subprocess.run([binary, tmp, cases], cwd=tmp, check=True, timeout=60)


def check_migration(tmp, core):
    # Keep the actual migration control flow. Exclude all credential code and
    # substitute only the two process-global resources with isolated fixtures.
    identity = (SUPPORT / "IdentityMigration.swift").read_text()
    prefix, boundary, _ = identity.partition("    private static func migrateKeychainKey(")
    if not boundary or prefix.count("FileManager.default") != 2 or "SecItem" in prefix:
        raise ValueError("review migration isolation before executing the probe")
    identity = prefix.replace("import Security", "import JotCore").replace("FileManager.default", "ProbeFiles.shared")
    identity += "    private static func migrateKeychainKey(service: String) {}\n}\n"
    formatting = (SUPPORT / "FormattingSettingsMigration.swift").read_text()
    injected = tmp / "Migrations.swift"
    injected.write_text((identity + formatting).replace("UserDefaults", "ProbeDefaults"))
    exe = tmp / "Migration"
    compile_swift("-default-isolation", "MainActor", "-I", tmp, injected, HERE / "MigrationProbe.swift",
                  core, "-o", exe)
    return subprocess.run([exe], cwd=tmp).returncode


def main():
    with tempfile.TemporaryDirectory(prefix="jot-startup-") as directory:
        tmp = Path(directory)
        core = module(tmp, "JotCore", *(SUPPORT / f"{name}.swift"
                                      for name in ("Log", "AppIdentity", "FileLayout", "UpdateFeed")))
        failed = False
        try:
            check_updater(tmp, core)
        except (ValueError, KeyError, subprocess.CalledProcessError) as error:
            print(f"FAIL updater: {error}", flush=True)
            failed = True
        check_setup(tmp, core)
        migration = check_migration(tmp, core)
        return int(failed or migration != 0)


if __name__ == "__main__":
    raise SystemExit(main())
