"""Compile the shipping Windows typing logic against inert, managed event records."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
PLATFORM = WIN / "src/WhisperJot.Platform.Windows"
TESTS = WIN / "tests/WhisperJot.Core.Tests"


def isolate():
    adapter = (PLATFORM / "SyntheticInput.cs").read_text()
    # Preserve the count comparison but intercept both native calls. These
    # stand-ins have no native layout, operating system bindings or handles.
    for original, model in [
        ("PInvoke.SendInput(inputs, sizeof(INPUT))", "Recorder.Accept(inputs)"),
        ("PInvoke.MapVirtualKey((uint)key, MAP_VIRTUAL_KEY_TYPE.MAPVK_VK_TO_VSC)", "key"),
        ("static unsafe int SendCount", "static int SendCount"),
    ]:
        if adapter.count(original) != 1:
            raise ValueError(f"review typing adapter boundary at {original}")
        adapter = adapter.replace(original, model)
    keyboard = (PLATFORM / "SendInputKeyboard.cs").read_text()
    if any(token in adapter + keyboard for token in ("PInvoke", "DllImport", "LibraryImport", "unsafe", "extern ")):
        raise ValueError("review event isolation before compiling")
    return adapter, keyboard


def clipboard_source():
    source = (PLATFORM / "Win32Clipboard.cs").read_text()
    methods = source[source.index("    public uint SequenceNumber"):source.index("    /// <summary>Destroys the owner window")]
    # Preserve the read, conditional write and restore logic. The fixture
    # supplies an isolated clipboard per test in place of the native calls.
    for original, model in [
        ("PInvoke.GetClipboardSequenceNumber()", "Revision"),
        ("PInvoke.EnumClipboardFormats", "NextFormat"),
        ("PInvoke.EmptyClipboard()", "Clear()"),
        ("(uint)CLIPBOARD_FORMAT.CF_UNICODETEXT", "TextFormat"),
        ("private unsafe ClipboardContents", "private ClipboardContents"),
        ("private static bool WriteTextOpen", "private bool WriteTextOpen"),
        ("private static bool RestoreOpen", "private bool RestoreOpen"),
    ]:
        if original not in methods:
            raise ValueError(f"review clipboard boundary at {original}")
        methods = methods.replace(original, model)
    if any(token in methods for token in ("PInvoke", "DllImport", "LibraryImport", "unsafe", "extern ")):
        raise ValueError("review clipboard isolation before compiling")
    return (HERE / "ClipboardTests.cs").read_text().replace("/* clipboard methods */", methods)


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
    adapter, keyboard = isolate()
    (tmp / "ClipboardTests.cs").write_text(clipboard_source())
    (tmp / "SyntheticInput.cs").write_text(adapter)
    (tmp / "SendInputKeyboard.cs").write_text(keyboard)
    fakes = (TESTS / "Insertion/InsertionTests.cs").read_text()
    fakes = fakes[:fakes.index("public sealed class InsertionCoordinatorTests")]
    (tmp / "Devices.cs").write_text(fakes.replace("using WhisperJot.Core.Tests.Transcription;", ""))
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", TESTS / "Session/CoordinatorHarness.cs",
                 HERE / "Recorder.cs", HERE / "TypingTests.cs"]:
        shutil.copy(item, tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "12"],
                          cwd=tmp, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-typing-") as directory:
        raise SystemExit(run(Path(directory)))
