"""Run the portable portion of WasapiCapture and the real session coordinator."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
TESTS = WIN / "tests/WhisperJot.Core.Tests"


def between(text, start, end):
    if text.count(start) != 1 or text.count(end) != 1:
        raise ValueError(f"review capture extraction from {start} through {end}")
    return text[text.index(start):text.index(end)]


def portable():
    # Keep the actual channel, accounting, stop and write loop. No capture
    # thread is started. The probe schedules packets and a successful reopen.
    source = (WIN / "src/WhisperJot.Platform.Windows/WasapiCapture.cs").read_text()
    fields = between(source, "    private readonly ILogger _log;", "    /// <inheritdoc/>\n    public async Task StartAsync")
    # These three declarations belong solely to the omitted device pump.
    fields = fields.replace(between(fields, "    /// <summary>Packets the device", "    private int _stopped;"), "")
    for event in ("DeviceChanged", "EngineDied"):
        declaration = f"    /// <inheritdoc/>\n    public event EventHandler<AudioCaptureMessageEventArgs>? {event};\n"
        if fields.count(declaration) != 1:
            raise ValueError(f"review capture event {event}")
        fields = fields.replace(declaration, "")
    stop = between(source, "    public async Task<AudioCaptureResult> StopAsync()", "\n    [System.Diagnostics.CodeAnalysis.SuppressMessage")
    writer = between(source, "    private async Task WriteLoopAsync()", "    /// <summary>One open WASAPI")
    restart = between(source, "                stream = null;\n                lock (_gapMarkers)", "                if (_stopRequested || ++rebuilds")
    constants = between(source, "    private const int LevelWindowFrames", "    /// <summary>HRESULT_FROM_WIN32")
    logs = source[source.index("    private static partial class Log"):]
    if writer.count("_writer!.Write(samples);") != 1 or "PInvoke" in fields + stop + writer + restart:
        raise ValueError("review capture fault injection and platform boundary")
    writer = writer.replace("_writer!.Write(samples);", "CheckWrite();\n                    _writer!.Write(samples);")
    return (between(source, "using System.Buffers;", "using Windows.Win32;")
            + "using WhisperJot.Core.Audio;\nusing WhisperJot.Core.Storage;\n"
            + "namespace WhisperJot.Platform.Windows;\npublic sealed partial class WasapiCapture\n{\n"
            + constants + fields + stop + writer
            + "    private void Reopen()\n    {\n" + restart[restart.index("                lock"):] + "    }\n"
            + logs)


def packet_binding():
    source = (WIN / "src/WhisperJot.Platform.Windows/WasapiCapture.cs").read_text()
    setup = between(source, "                var format = new WAVEFORMATEX", "                @event = PInvoke.CreateEvent")
    for flag in ("AUDCLNT_SHAREMODE_SHARED", "AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM",
                 "AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY", "0, 0, &format, null"):
        if setup.count(flag) != 1:
            raise ValueError(f"review WASAPI conversion request: {flag}")
    format_code = setup[:setup.index("};") + 2].replace("new WAVEFORMATEX", "new Format")
    format_code = format_code.replace("(ushort)PInvoke.WAVE_FORMAT_PCM", "1")
    if "PInvoke." in format_code:
        raise ValueError("review native format")
    body = managed_pump(source)
    return ((HERE.parent / "mixing/Packets.cs").read_text()
            .replace("/* format */", format_code).replace("/* pump */", body))


def managed_pump(source):
    body = between(source, "    private unsafe bool Pump(Stream stream)", "    private async Task WriteLoopAsync()")
    changes = {
        "private unsafe bool Pump(Stream stream)": "private bool Pump(Device stream)",
        "PInvoke.WaitForSingleObject(stream.Event, WaitTimeoutMilliseconds);": "stream.Wait(WaitTimeoutMilliseconds);",
        "byte* data;": "",
        "stream.Capture.GetBuffer(&data, out var available, out var flags, null, null);":
            "var data = stream.Capture.GetBuffer(out var available, out var flags);",
        "new ReadOnlySpan<short>(data, (int)available)": "data.AsSpan(0, (int)available)",
    }
    for old, new in changes.items():
        if body.count(old) != 1:
            raise ValueError(f"review device boundary: {old}")
        body = body.replace(old, new)
    body = body.replace("_AUDCLNT_BUFFERFLAGS.", "Flags.")
    if "PInvoke." in body or "unsafe" in body:
        raise ValueError("review native boundary")
    return body


def project_file(tmp):
    # Reuse the repository's test SDK, pinned packages, dispatcher and fake time.
    project = (TESTS / "WhisperJot.Core.Tests.csproj").read_text()
    project = project[:project.index('  <ItemGroup>\n    <ProjectReference')]
    core = escape(str(WIN / "src/WhisperJot.Core/WhisperJot.Core.csproj"))
    project += f"""  <PropertyGroup>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup><ProjectReference Include="{core}" /></ItemGroup>
</Project>"""
    path = tmp / "WhisperJot.Core.Tests.csproj"
    path.write_text(project)
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", TESTS / "Session/CoordinatorHarness.cs"]:
        shutil.copy(item, tmp)
    return path


def run(tmp):
    path = project_file(tmp)
    (tmp / "Capture.cs").write_text(portable())
    (tmp / "Packets.cs").write_text(packet_binding())
    shutil.copy(HERE / "CaptureProbe.cs", tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "7"], cwd=tmp).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-capture-") as directory:
        raise SystemExit(run(Path(directory)))
