"""Portable import UI and manifest-write interruption probes."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
SRC = WIN / "src"
PAGES = SRC / "WhisperJot.App/Pages"
PLATFORM = SRC / "WhisperJot.Platform.Windows"


def binding():
    page = (PAGES / "TranscriptionPage.Local.cs").read_text()
    markup = (PAGES / "TranscriptionPage.xaml").read_text()
    services = (PLATFORM / "WhisperJotServices.cs").read_text()
    if ('Click="OnImport"' not in markup or 'AutomationProperties.Name="{x:Bind RemoveName}"' not in markup
            or 'Text="{x:Bind Name}"' not in markup or "var row = RowOf(model);" not in page
            or "RowSync.Apply(_models, rows, row => row.Id, ReferenceEquals)" not in page):
        raise ValueError("review picker refresh and label bindings")
    rows = page[page.index("    private LocalModelRow RowOf("):page.index("    /// <summary>A download started,")]
    action = page.split("    private async void OnImport(")[1].split("\n    }", 1)[0]
    action = action[action.index("        try\n"):]
    imported, = [line for line in services.splitlines() if "IReadOnlyList<GgufModel> Imported =>" in line]
    start = services.index("    public async Task<GgufModel> ImportAsync(")
    copy = services[start:services.index("\n    }", start) + 6]
    if "await _services.ImportAsync" not in action or "Imports.ImportAsync(" not in copy or "OnLocalModelArrived(model)" not in copy:
        raise ValueError("review import completion and refresh")
    return ((HERE / "Picker.cs").read_text().replace("/* rows */", rows)
            .replace("/* action */", action).replace("/* service */", imported + "\n" + copy))


def interruption():
    # Substitute a short write inside the real durable manifest writer.
    source = (SRC / "WhisperJot.Core/Transcription/Gguf/ImportedModels.cs").read_text()
    atomic = (SRC / "WhisperJot.Core/Storage/AtomicFile.cs").read_text()
    write = "AtomicFile.Write(receipt, json);"
    wait = "Publication.WaitAsync(cancellationToken)"
    if source.count(write) != 1 or atomic.count("stream.Write(bytes);") != 1 or source.count(wait) != 2:
        raise ValueError("review manifest publication and admission")
    writer = atomic[atomic.index("internal static class AtomicFile"):].replace("AtomicFile", "InterruptedFile")
    writer = writer.replace("stream.Write(bytes);", "ManifestWrite.Interrupt(stream, bytes);")
    body = source[source.index("public sealed class ImportedModels"):source.index("[JsonSourceGenerationOptions(")]
    interrupt = body.replace("ImportedModels", "InterruptedImport").replace(write, "InterruptedFile.Write(receipt, json);")
    race = body.replace("ImportedModels", "InterleavedImport")
    race = race.replace("private readonly string _directory;", "private readonly string _directory;\n" + (HERE / "Steps.cs").read_text())
    race = race.replace(wait, "EnterAsync(cancellationToken)", 1)
    for action, marker in [("C", "await EnterAsync(cancellationToken)"), ("P", "if (replace)"), ("M", write),
                           ("!", "await PublishAsync(temporary, manifest, cancellationToken).ConfigureAwait(false);")]:
        if race.count(marker) != 1:
            raise ValueError("review import steps")
        hook = f"await BeforeAsync('{action}', Model(manifest), cancellationToken).ConfigureAwait(false);"
        race = race.replace(marker, marker + "\n            " + hook if action == "!" else hook + "\n            " + marker)
    marker = "File.Delete(ManifestOf(model.Id));"
    if race.count(marker) != 1 or race.count("File.Delete(FileOf(model.Id));") != 1:
        raise ValueError("review removal steps")
    race = race.replace(marker, "_removedFile = true;\n            await _allowManifestDelete.Task.ConfigureAwait(false);\n            " + marker)
    # A non-exclusive semaphore reproduces all ten old schedules, including
    # the four unmatched pairs. No storage operation is replaced here.
    control = race.replace("InterleavedImport", "UnguardedImport").replace("Publication = new(1, 1)", "Publication = new(2, 2)")
    return source[source.index("using System.Globalization;"):source.index("/// <summary>What an imported")] + writer + interrupt + race + control


def run(root, fixtures):
    core = escape(str(SRC / "WhisperJot.Core/WhisperJot.Core.csproj"))
    path = root / "Probe.csproj"
    path.write_text(f"""<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <OutputType>Exe</OutputType>
    <AssemblyName>WhisperJot.Core.Tests</AssemblyName>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup><ProjectReference Include="{core}" /></ItemGroup>
</Project>""")
    for item in (WIN / "global.json", WIN / "Directory.Packages.props", PAGES / "LocalModelRow.cs",
                 PLATFORM / "SerialSynchronizationContext.cs"):
        shutil.copy(item, root)
    (root / "Picker.cs").write_text(binding())
    (root / "InterruptedImport.cs").write_text(interruption())
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    subprocess.run([dotnet, "build", path, "--nologo", "-v:q"], cwd=root, check=True, timeout=120)
    program = root / "bin/Debug/net10.0/WhisperJot.Core.Tests.dll"
    return subprocess.run([dotnet, program, fixtures, root / "copies"], cwd=root, timeout=60).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-picker-") as directory:
        raise SystemExit(run(Path(directory), Path(sys.argv[1]).resolve()))
