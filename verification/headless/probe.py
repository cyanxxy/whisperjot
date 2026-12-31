"""Compile the headless entry point against isolated services and the real Core."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

from check import admission, schedules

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
    return (imports + "using Console = ProbeConsole;\nusing ConsoleCancelEventHandler = System.EventHandler<ProbeConsole.Signal>;\n"
            + "internal static partial class Program { public static int Invoke(string[] args) {\n"
            + "s_lastLine = null;\nconst string Usage = " + body + "\n} }\n"
            + "/// <summary>Holds the last status line" + last)


def readiness():
    source = (PLATFORM / "WhisperJotServices.cs").read_text()
    # Exercise the actual startup gate and cleanup. Substitute the fixture
    # root, virtual clock and the platform services that follow admission.
    factory = source[source.index("    public static async Task<WhisperJotServices> CreateAsync"):
                     source.index("    private WhisperJotServices(")]
    for original, substitute in [
        ("new FileLayout(AppFolders.DataRoot(identity))", "Scenario.Current.Layout"),
        ("new SettingsStore(layout, TimeProvider.System,", "new SettingsStore(layout, Scenario.Current.Clock,"),
        ("await store.WaitForSettingsAsync(cancellationToken)", "await DriveLoadAsync(store, cancellationToken)"),
        ("new WhisperJotServices(owner, loggers, TimeProvider.System, identity, layout, held, store)",
         "new WhisperJotServices(owner, held, store)"),
    ]:
        if factory.count(original) != 1:
            raise ValueError(f"review service construction at {original}")
        factory = factory.replace(original, substitute)
    methods = [factory]
    for signature in ["bool IsServiceReady(", "GgufModel? ChosenLocalModel(", "string DictationLanguage =>"]:
        marker = "    public " + signature
        if source.count(marker) != 1:
            raise ValueError(f"review readiness extraction for {signature}")
        methods.append(marker + source.split(marker)[1].split(";")[0] + ";")
    # Keep the linked lifetime, admission guards, startup completion and
    # shutdown awaits intact. Isolate Windows devices and background jobs.
    methods.extend(["private readonly CancellationTokenSource _lifetime = new();",
                    "private TaskCompletionSource? _startupFinished;", "private int _disposed;"])
    start = source[source.index("    public async Task StartAsync("):].split("\n    }", 1)[0] + "\n    }"
    for original, substitute in [
        ("await Hook.StartAsync();", "await ArmHookAsync();"),
        ("await _workstation.StartAsync(token);", "await Task.Yield();"),
        ("await Recovery.ScanAndRecoverAsync(token);", "await DuringRecoveryAsync(token);"),
        ("await RetryQueue.StartAsync(token);", "await DuringDrainAsync(token);"),
        ("PrewarmIfChosen(Settings.Current);", "_run.Prewarmed = true;"),
        ("_retentionTimer = _time.CreateTimer(_ => PurgeExpiredAudio(), null, TimeSpan.Zero, RetentionInterval);", ""),
    ]:
        if start.count(original) != 1:
            raise ValueError(f"review service startup at {original}")
        start = start.replace(original, substitute)
    methods.append(start)
    stop = source[source.index("    public void BeginTermination()"):source.index("    public async ValueTask DisposeAsync()")]
    stop += source[source.index("    public async ValueTask DisposeAsync()"):].split("\n    }", 1)[0] + "\n    }"
    for original in ["Settings.Changed -= OnSettingsChanged;",
                     "ModelDownloads.CancelAll();", "_retentionTimer?.Dispose();", "_switchDrain.Dispose();",
                     "_workstation.Dispose();", "Hook.Dispose();", "RetryQueue.Dispose();", "_speechRuntime.Dispose();",
                     "_paster.Dispose();", "_clipboard.Dispose();", "_network.Dispose();", "_http.Dispose();",
                     "_downloads.Dispose();", "Dictionary.Dispose();", "LearningEvidence.Dispose();", "_detectorGate.Dispose();"]:
        if stop.count(original) != 1:
            raise ValueError(f"review service disposal at {original}")
        stop = stop.replace(original, "")
    methods.append(stop.replace("RetryQueue.BeginTermination();", "_run.QueueStopping = true;")
                   .replace("_folderLock.Dispose();", "Assert.Same(_owner, SynchronizationContext.Current); _held.Dispose(); _run.Disposed = true;"))
    return ("using Microsoft.Extensions.Logging;\nusing WhisperJot.Core.Storage;\nusing WhisperJot.Core.Settings;\nusing WhisperJot.Core.Transcription;\nusing WhisperJot.Core.Transcription.Gguf;\n"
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
  <ItemGroup><ProjectReference Include="{core}" /><None Update="identity.json;schedules.txt;admission.txt" CopyToOutputDirectory="Always" /></ItemGroup>
</Project>"""
    path = directory / "WhisperJot.Core.Tests.csproj"
    path.write_text(project)
    (directory / "schedules.txt").write_text("\n".join(schedules()))
    (directory / "admission.txt").write_text("\n".join(admission()))
    (directory / "Entry.cs").write_text(entry())
    (directory / "Readiness.cs").write_text(readiness())
    (directory / "StderrLogger.cs").write_text("using Console = ProbeConsole;\n" + (CLI / "StderrLogger.cs").read_text())
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", WIN.parent / "shared/identity.json",
                 TESTS / "Session/CoordinatorHarness.cs",
                 PLATFORM / "SerialSynchronizationContext.cs", HERE / "Fixtures.cs", HERE / "HeadlessTests.cs"]:
        shutil.copy(item, directory)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "18"],
                          cwd=directory, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-cli-") as directory:
        raise SystemExit(run(Path(directory)))
