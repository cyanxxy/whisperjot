"""Compile the Windows runtime with managed device and decoder stand-ins."""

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
    source = (PLATFORM / "GgufRuntime.cs").read_text()
    native = (PLATFORM / "GgufTranscribeNative.cs").read_text()
    codes = native[native.index("    internal const int Ok"):native.index("    /// <summary>Which public struct")]
    # Preserve the production status and text decisions on both sides
    # of Run. Omit only the marshalling and native call.
    first = source.index("        var parameters = default(GgufTranscribeNative.RunParams);")
    end = source.index("        if (status == GgufTranscribeNative.Ok && _onGpu)", first)
    source = (source[:first] + "        var status = Guarded(() => GgufTranscribeNative.Run(session, language));\n"
              + source[end:]).replace("private unsafe int Run(", "private int Run(")
    for check, value in [("HasVulkan", "true"), ("IsPresent", "true")]:
        marker = f"    public static bool {check} => "
        start = source.index(marker)
        source = source[:start] + marker + value + source[source.index(";", start):]
    # The comparison is real. Only the timing source is synthetic.
    start = source.index("    private TimeSpan? WarmRun(IntPtr session)")
    end = source.index("    private static GpuDevice? DeviceOf", start)
    source = source[:start] + """    private TimeSpan? WarmRun(IntPtr session) =>
        GgufTranscribeNative.WarmTime(session);

""" + source[end:]
    source = source.replace("Environment.GetEnvironmentVariable", "GgufTranscribeNative.GetVariable")
    source = source.replace("Environment.SetEnvironmentVariable", "GgufTranscribeNative.SetVariable")
    if any(token in source + codes for token in ("LibraryImport", "DllImport", "Marshal.", "unsafe ", "Environment.")):
        raise ValueError("review native boundary before running")
    return source, codes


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
    runtime, codes = isolate()
    (tmp / "GgufRuntime.cs").write_text(runtime)
    (tmp / "Devices.cs").write_text((HERE / "Devices.cs").read_text().replace("/* codes */", codes))
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", HERE / "RuntimeTests.cs"]:
        shutil.copy(item, tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "7"],
                          cwd=tmp, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-runtime-") as directory:
        raise SystemExit(run(Path(directory)))
