"""Compile the WinUI pill's enqueue and dismissal decisions against Core."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
APP = WIN / "src/WhisperJot.App"


def handlers():
    source = (APP / "PillWindow.xaml.cs").read_text()
    start = source.index("    private void OnDrained(")
    listeners = source[start:source.index("    private void OnSettingsChanged(", start)]
    start = source.index("    private void Rest()")
    dismissal = source[start:source.index("        _shownKind = PillKind.Hidden;", start)]
    start = source.index("    private void OnCoordinatorChanged(")
    present = source[start:source.index("        if (_meterTranscribing", start)]
    if "_notices.TakeHeld()" not in dismissal or "_presenter.Present" not in present:
        raise ValueError("review the pill's held-notice and presentation paths")
    return listeners + dismissal + "        Idle();\n    }\n" + present + "    }\n"


def run(tmp):
    project = (WIN / "tests/WhisperJot.Core.Tests/WhisperJot.Core.Tests.csproj").read_text()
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
    probe = (HERE / "PillTests.cs").read_text().replace("/* handlers */", handlers())
    (tmp / "PillTests.cs").write_text(probe)
    for item in [WIN / "Directory.Packages.props", WIN / "global.json"]:
        shutil.copy(item, tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "3"],
                          cwd=tmp, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-pills-") as directory:
        raise SystemExit(run(Path(directory)))
