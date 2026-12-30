"""Run Windows message routing with a simulated hook thread and real Core."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from verification.typing.windows import isolate

WIN = HERE.parents[1] / "windows"
PLATFORM = WIN / "src/WhisperJot.Platform.Windows"
TESTS = WIN / "tests/WhisperJot.Core.Tests"


def part(source, first, last):
    if source.count(first) != 1 or source.count(last) != 1:
        raise ValueError(f"review workstation extraction from {first} to {last}")
    return source[source.index(first):source.index(last)]


def handlers():
    events = (PLATFORM / "WorkstationEvents.cs").read_text()
    services = (PLATFORM / "WhisperJotServices.cs").read_text()
    hook = (PLATFORM / "KeyboardHook.cs").read_text()
    result = ["using WhisperJot.Core.Hotkey;", "internal sealed partial class Workstation {",
              part(events, "    private const uint WtsSessionChange", "    private const uint NotifyForThisSession"),
              part(events, "    public event EventHandler? Locked;", "    /// <summary>\n    /// Starts watching."),
              part(events, "    private void Raise(uint message", "    private static partial class Log"),
              "}", "internal sealed partial class Bridge {", "    private void Bind() {",
              part(services, "        _workstation.Locked +=", "        _workstation.Resumed +="),
              next(line for line in services.splitlines() if "_workstation.Resumed +=" in line),
              "}", part(services, "    private void OnHotkeyIntent(", "    private void OnCoordinatorChanged("),
              "}", "internal sealed partial class SimulatedHook {", "    private void Reinstall(bool afterAbsence) {"]
    # The physical keys use stable synthetic ids in place of virtual-key codes.
    recovery = part(hook, "        _keyboard.ForgetReleasedKeys(", "    private void DrainCommands()")
    body = recovery.split("\n    }", 1)[0]
    result.extend([body.replace("IsPhysicallyDown((VIRTUAL_KEY)key)", "_held.Contains((PhysicalKey)key)"), "    }", "}"])
    generated = "\n".join(result)
    if "PInvoke" in generated or "Emit(_keyboard.Resync" not in generated:
        raise ValueError("review the simulated device boundary")
    return generated


def run(tmp):
    project = (TESTS / "WhisperJot.Core.Tests.csproj").read_text()
    project = project[:project.index('  <ItemGroup>\n    <ProjectReference')]
    core = escape(str(WIN / "src/WhisperJot.Core/WhisperJot.Core.csproj"))
    path = tmp / "WhisperJot.Core.Tests.csproj"
    path.write_text(project + f"""  <PropertyGroup>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup><ProjectReference Include="{core}" /></ItemGroup>
</Project>""")
    (tmp / "Bindings.cs").write_text(handlers())
    adapter, keyboard = isolate()
    (tmp / "SyntheticInput.cs").write_text(adapter)
    (tmp / "SendInputKeyboard.cs").write_text(keyboard)
    shutil.copy(HERE.parent / "typing/Recorder.cs", tmp)
    insertion = (TESTS / "Insertion/InsertionTests.cs").read_text()
    fakes = insertion[:insertion.index("public sealed class InsertionCoordinatorTests")]
    (tmp / "Devices.cs").write_text(fakes.replace("using WhisperJot.Core.Tests.Transcription;", ""))
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", TESTS / "Session/CoordinatorHarness.cs",
                 HERE / "WorkstationTests.cs"]:
        shutil.copy(item, tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "4"],
                          cwd=tmp, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-workstation-") as directory:
        raise SystemExit(run(Path(directory)))
