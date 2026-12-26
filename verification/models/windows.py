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
    if "await _services.ImportAsync" not in action or "OnLocalModelArrived(model)" not in copy:
        raise ValueError("review import completion and refresh")
    return ((HERE / "Picker.cs").read_text().replace("/* rows */", rows)
            .replace("/* action */", action).replace("/* service */", imported + "\n" + copy))


def interruption():
    # Keep the application copy and publication code, substituting only the
    # final write. Use the same Core serializer and catalog as the importer.
    source = (SRC / "WhisperJot.Core/Transcription/Gguf/ImportedModels.cs").read_text()
    if source.count("await File.WriteAllTextAsync(") != 1:
        raise ValueError("review manifest publication")
    body = source[source.index("public sealed class ImportedModels"):source.index("[JsonSourceGenerationOptions(")]
    interrupt = body.replace("ImportedModels", "InterruptedImport")
    interrupt = interrupt.replace("await File.WriteAllTextAsync(", "await ManifestWrite.InterruptAsync(")
    # Execute both actual deletion statements in all the gaps of the
    # duplicate-import publication sequence. No parallel file operations.
    check = "if (GgufCatalog.Size(FileOf(manifest.Id)) != bytes)"
    deletion = body.split("public void Remove(GgufModel model)")[1].split("\n    }", 1)[0]
    deletes = [line.strip() for line in deletion.splitlines() if "File.Delete(" in line]
    if body.count(check) != 1 or len(deletes) != 2 or "FileOf(" not in deletes[0] or "ManifestOf(" not in deletes[1]:
        raise ValueError("review import and remove sequencing")
    race = body.replace("ImportedModels", "InterleavedImport")
    hooks = (HERE / "Steps.cs").read_text().replace("/* delete bytes */", deletes[0]).replace("/* delete manifest */", deletes[1])
    race = race.replace("private readonly string _directory;", "private readonly string _directory;\n" + hooks)
    race = race.replace(check, """Before('C', Model(manifest));
            bool replace = GgufCatalog.Size(FileOf(manifest.Id)) != bytes;
            Before('P', Model(manifest));
            if (replace)""")
    race = race.replace("await File.WriteAllTextAsync(", "Before('M', Model(manifest));\n            await File.WriteAllTextAsync(")
    race = race.replace("return Model(manifest);", "Before('!', Model(manifest));\n            return Model(manifest);")
    return source[source.index("using System.Globalization;"):source.index("/// <summary>What an imported")] + interrupt + race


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
