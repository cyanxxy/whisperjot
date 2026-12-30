"""Compile offline launch probes in a disposable directory on macOS."""

import json
import plistlib
from pathlib import Path
import subprocess
import tempfile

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


def check_setup(tmp, core):
    controller = (APP / "DictationController.swift").read_text()
    delegate = (APP / "AppDelegate.swift").read_text()
    menu = (APP / "StatusItem/StatusItemController.swift").read_text()
    if ('action: #selector(runSetup)' not in menu or 'func runSetup() { onRunSetup() }' not in menu
            or 'onRunSetup: { [weak controller] in controller?.presentOnboarding(resuming: false) }' not in delegate
            or 'presentOnboarding(at: resuming ? OnboardingPolicy.savedStep() : .welcome)' not in controller):
        raise ValueError("review the manual setup action")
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
    policy = (SUPPORT / "OnboardingPolicy.swift").read_text()
    source = tmp / "Setup.swift"
    source.write_text("import JotCore\n" + policy + "\n" + probe)
    binary = tmp / "Setup"
    compile_swift("-default-isolation", "MainActor", "-I", tmp, source, core, "-o", binary)
    subprocess.run([binary, tmp], cwd=tmp, check=True)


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
