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
    props = target["info"]["properties"]
    plist = plistlib.loads((MAC / target["info"]["path"]).read_bytes())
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
        migration = check_migration(tmp, core)
        return int(failed or migration != 0)


if __name__ == "__main__":
    raise SystemExit(main())
