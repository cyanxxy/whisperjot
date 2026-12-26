"""Compile the headless entry point against isolated services and the real Core."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

from check import schedules

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
SRC = WIN / "src"
CLI = SRC / "WhisperJot.Headless"
PLATFORM = SRC / "WhisperJot.Platform.Windows"
TESTS = WIN / "tests/WhisperJot.Core.Tests"


def entry():
    source = (CLI / "Program.cs").read_text()
    imports, body = source.split("const string Usage = ")
    body, last = body.split("/// <summary>Holds the last status line")
    if body.count("Console.CancelKeyPress +=") != 1 or "System.Console" in source:
        raise ValueError("review console isolation")
    # Keep the entire argument parser and local functions. One invocation
    # per fixture. A fresh process would also reset the last status line.
    return (imports + "using Console = ProbeConsole;\n"
            + "internal static partial class Program { public static int Invoke(string[] args) {\n"
            + "s_lastLine = null;\nconst string Usage = " + body + "\n} }\n"
            + "/// <summary>Holds the last status line" + last)


def readiness():
    source = (PLATFORM / "WhisperJotServices.cs").read_text()
    methods = []
    for signature in ["bool IsServiceReady(", "GgufModel? ChosenLocalModel(", "string DictationLanguage =>"]:
        marker = "    public " + signature
        if source.count(marker) != 1:
            raise ValueError(f"review readiness extraction for {signature}")
        methods.append(marker + source.split(marker)[1].split(";")[0] + ";")
    # Keep every startup await in source order. The platform and recovery
    # side effects are controlled, including one suspension with a live hook.
    start = source.split("    public async Task StartAsync(", 1)[1].split("\n    }", 1)[0]
    replacements = {
        "await Hook.StartAsync();": "await ArmHookAsync();",
        "await _workstation.StartAsync(cancellationToken);": "await Task.Yield();",
        "await Recovery.ScanAndRecoverAsync(cancellationToken);": "await DuringRecoveryAsync();",
        "await RetryQueue.StartAsync(cancellationToken);": "await Task.Yield();",
    }
    calls = [line.strip() for line in start.splitlines() if "await " in line]
    if sorted(calls) != sorted(replacements):
        raise ValueError("review the service startup barriers")
    methods.append("public async Task StartAsync() {\n" + "\n".join(replacements[c] for c in calls) + "\n}")
    stop = source.split("    public async ValueTask DisposeAsync()", 1)[1].split("\n    }", 1)[0]
    keep = [line.strip() for line in stop.splitlines()
            if "Coordinator." in line or "await " in line or line.strip() in ("Settings.Dispose();", "_folderLock.Dispose();")]
    if keep.count("await _lifetime.CancelAsync();") != 1:
        raise ValueError("review the service shutdown barriers")
    released = "\n".join(keep).replace("await _lifetime.CancelAsync();", "await Task.Yield();")
    methods.append("public async ValueTask DisposeAsync() {\nAssert.Same(_owner, SynchronizationContext.Current);\n"
                   + released.replace("_folderLock.Dispose();", "_held.Dispose();") + "\n_run.Disposed = true;\n}")
    return ("using WhisperJot.Core.Settings;\nusing WhisperJot.Core.Transcription.Gguf;\n"
            + "namespace WhisperJot.Platform.Windows;\ninternal sealed partial class WhisperJotServices {\n"
            + "\n".join(methods) + "\n}\n")


def run(directory):
    # Reuse the repository's pinned test packages and fake devices. No
    # reference to the real platform assembly or any Windows API is present.
    project = (TESTS / "WhisperJot.Core.Tests.csproj").read_text()
    project = project[:project.index('  <ItemGroup>\n    <ProjectReference')]
    core = escape(str(SRC / "WhisperJot.Core/WhisperJot.Core.csproj"))
    project += f"""  <PropertyGroup>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup><ProjectReference Include="{core}" /><None Update="identity.json;schedules.txt" CopyToOutputDirectory="Always" /></ItemGroup>
</Project>"""
    path = directory / "WhisperJot.Core.Tests.csproj"
    path.write_text(project)
    (directory / "schedules.txt").write_text("\n".join(schedules()))
    (directory / "Entry.cs").write_text(entry())
    (directory / "Readiness.cs").write_text(readiness())
    (directory / "StderrLogger.cs").write_text("using Console = ProbeConsole;\n" + (CLI / "StderrLogger.cs").read_text())
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", WIN.parent / "shared/identity.json",
                 TESTS / "Session/CoordinatorHarness.cs",
                 PLATFORM / "SerialSynchronizationContext.cs", HERE / "Fixtures.cs", HERE / "HeadlessTests.cs"]:
        shutil.copy(item, directory)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "9"],
                          cwd=directory, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-cli-") as directory:
        raise SystemExit(run(Path(directory)))
