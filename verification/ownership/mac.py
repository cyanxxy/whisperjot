"""Drive the compiled AppDelegate admission and URL rules over simulated launches."""

from collections import Counter
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
APP = HERE.parents[1] / "macos/App/Sources/AppDelegate.swift"


def source():
    delegate = APP.read_text()
    will = delegate.split("func applicationWillFinishLaunching(")[1].split("\n    }", 1)[0]
    lookup = "NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)"
    if will.count(lookup) != 1 or will.count("NSApp.terminate(nil)") != 1:
        raise ValueError("review process lookup")
    admission = will[will.index("let others = "):].replace(lookup, "visible")
    admission = (admission.replace("ProcessInfo.processInfo.processIdentifier", "pid")
                 .replace("NSApp.terminate(nil)", 'calls.append("exit")')
                 .replace("IdentityMigration.runIfNeeded()", 'calls.append("identity")')
                 .replace("FormattingSettingsMigration.runIfNeeded()", 'calls.append("format")'))
    admission = "\n".join(line for line in admission.splitlines() if "Log.session" not in line)
    replay = delegate[delegate.index("for url in pendingLaunchURLs"):delegate.index("pendingLaunchURLs.removeAll()")]
    replay += "pendingLaunchURLs.removeAll()"
    if delegate.index("dictationController = controller") > delegate.index("for url in pendingLaunchURLs"):
        raise ValueError("review cold delivery")
    links = delegate[delegate.index("private var pendingLaunchURLs"):delegate.index("    #if DEBUG\n    private static func")]
    links = (links[:links.index("    @objc")] + "    func receive(_ value: String?) {\n"
             + "        guard let urlString = value,\n" + links[links.index("              let url = URL("):])
    # Stop at the onboarding launch. The later page jump needs a real view.
    links = links[:links.index("                if let section, let step")] + links[links.index('            case "start-hands-free"'):]
    if links.count("Task { @MainActor [weak self] in") != 1:
        raise ValueError("review URL scheduling boundary")
    links = links.replace("Task { @MainActor [weak self] in", "enqueue { [weak self] in")
    links = "\n".join("            default: break" if "default: Log." in line else line
                       for line in links.splitlines() if "Log.session.info" not in line)
    return ((HERE / "Launch.swift").read_text()
            .replace("/* admission */", admission).replace("/* replay */", replay).replace("/* links */", links))


def schedules(count, decisions):
    # Each process becomes visible, decides, then completes admission or
    # disappears. A winning process stays visible through the experiment.
    totals = Counter()

    def visit(phases, owners):
        if all(step == 3 for step in phases):
            totals[len(owners)] += 1
            return
        mask = sum(1 << i for i, step in enumerate(phases) if step in (1, 2) or i in owners)
        for i, step in enumerate(phases):
            if step == 3:
                continue
            next_owners = owners
            if step == 1 and decisions[mask, i, int(bool(owners))] == "register":
                next_owners = owners | {i}
            visit(phases[:i] + [step + 1] + phases[i + 1:], next_owners)

    visit([0] * count, set())
    return totals


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-launch-") as directory:
        path = Path(directory) / "Launch.swift"
        path.write_text(source())
        subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", path, "-o", path.with_suffix("")], check=True)
        result = subprocess.run([path.with_suffix("")], capture_output=True, text=True)
        if result.returncode:
            if "FAIL Mac launch decision" in result.stdout:
                print(result.stdout.strip())
                raise SystemExit(1)
            raise RuntimeError(result.stdout + result.stderr[:800])
        decisions = {}
        for line in result.stdout.splitlines():
            if line.startswith("decision "):
                _, mask, pid, occupied, verdict = line.split()
                decisions[int(mask), int(pid), int(occupied)] = verdict
            else:
                print(line)
        if len(decisions) != 24:
            raise RuntimeError("Missing Mac admission decisions")
        missed = []
        for n, expected in [(1, 1), (2, 20), (3, 1680)]:
            counts = schedules(n, decisions)
            if sum(counts.values()) != expected or any(size > 1 for size in counts):
                raise RuntimeError((n, counts))
            print(f"Mac {n} launches: {expected} orders, {counts[1]} kept one owner")
            if counts[0]:
                missed.append(f"{n} launches: {counts[0]} of {expected}")
        if missed:
            print("FAIL simultaneous Mac launches leave no owner:", ", ".join(missed))
            raise SystemExit(1)
