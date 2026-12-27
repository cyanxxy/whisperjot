"""Stop only a child recording synthetic audio, then launch a fresh reader."""

import asyncio
import os
from pathlib import Path
import signal
import shutil
import sys
from xml.sax.saxutils import escape

from verification.capture.probe import portable
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
PACKAGE = REPO / "macos/JotCore"
# A packet is at most 1,600 frames. Include the ends of audio blocks,
# short final packets, and the 400 ms and one-second decision boundaries.
CUTS = [1, 1599, 1600, 1601, 3200, 4095, 4096, 4097, 4608, 6399, 6400, 6401,
        8000, 15999, 16000, 16001, 32767, 32768, 32769, 64000]
CLOSED = [6400, 16000, 32769, 64000]


def fixture(path):
    path.mkdir(exist_ok=True)
    (path / "fixture").touch()
    return path


async def stop_at_sink(command, env, marker="AT_SINK"):
    # Python subprocess.kill on POSIX sends SIGKILL (reference checked
    # 2026-12-26). Never select a process by name or by an external PID.
    process = await asyncio.create_subprocess_exec(
        *command, env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT)
    failures = []
    try:
        while True:
            line = await asyncio.wait_for(process.stdout.readline(), 15)
            if not line:
                raise RuntimeError(f"worker stopped before {marker}: {failures}")
            if b": error:" in line:
                failures.append(line[:300].decode(errors="replace"))
            if line.strip() == f"{marker} {process.pid}".encode():
                if failures:
                    raise RuntimeError(f"worker assertions before {marker}: {failures}")
                process.kill()
                code = await asyncio.wait_for(process.wait(), 10)
                if code != -signal.SIGKILL:
                    raise RuntimeError(f"unexpected worker exit {code}")
                return
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()


def normal(command, env, marker):
    result = subprocess.run(command, env=env, capture_output=True, timeout=60, text=True)
    output = result.stdout + result.stderr
    if marker not in output or result.returncode:
        # xctest can dump its host environment on usage errors.
        details = [line[:220] for line in output.splitlines() if ": error:" in line or "Test Case " in line]
        raise RuntimeError(f"worker {marker} failed: {details[:6]}")
    return output


def mac(root):
    runner = subprocess.check_output(["xcrun", "--find", "xctest"], text=True).strip()
    bundle = PACKAGE / ".build/debug/JotCoreTests.xctest"
    writer = [runner, "-XCTest", "JotCoreTests.CaptureExitWorker/testRecord", bundle]
    reader = [runner, "-XCTest", "JotCoreTests.CaptureExitWorker/testRecover", bundle]
    cases = [(n, False) for n in CUTS] + [(n, True) for n in CLOSED]
    for frames, closed in cases:
        target = fixture(root / f"{'closed' if closed else 'exit'}-{frames:06d}")
        env = dict(os.environ, JOT_EXIT_MODE="record", JOT_EXIT_ROOT=str(target),
                   JOT_EXIT_FRAMES=str(frames), JOT_EXIT_CLOSE=str(int(closed)))
        if closed:
            normal(writer, env, "testRecord]' passed")
        else:
            asyncio.run(stop_at_sink(writer, env))
        if (target / "sent.pcm").stat().st_size != frames * 2:
            raise RuntimeError(f"missing synthetic frames at {frames}")
    env = dict(os.environ, JOT_EXIT_ROOT=str(root), JOT_EXIT_MODE="recover", JOT_EXIT_COUNT=str(len(cases)))
    result = subprocess.run(reader, env=env, capture_output=True, timeout=90, text=True)
    lines = (result.stdout + result.stderr).splitlines()
    observations = [line for line in lines if line.startswith("CAF ")]
    if len(observations) != len(cases):
        raise RuntimeError(f"expected {len(cases)} recovery reports, saw {len(observations)}")
    for line in sorted(observations):
        print(line)
    empty, = [line for line in lines if line.startswith("FLAC_EMPTY ")]
    unexpected = [line for line in lines if ": error:" in line and "no FLAC audio for" not in line]
    if result.returncode:
        for line in lines:
            if ": error:" in line:
                print(line[:400])
        if unexpected or not empty.removeprefix("FLAC_EMPTY "):
            print("FAIL Mac capture recovery: compare the CAF to the bytes handed to the live sink")
        if empty.removeprefix("FLAC_EMPTY "):
            print("FAIL recovered Mac FLAC has no frames:", empty.removeprefix("FLAC_EMPTY "))
    if all("status=recovered calls=1" in line for line in observations) and (not result.returncode or (
            not unexpected and empty.removeprefix("FLAC_EMPTY "))):
        print(f"PASS Mac master recovery: {len(CUTS)} process exits and {len(CLOSED)} closed controls")
    return result.returncode != 0


def windows(root):
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    win = REPO / "windows"
    core = win / "src/WhisperJot.Core"
    project = root / "Durable.csproj"
    project.write_text(f"""<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <OutputType>Exe</OutputType>
    <StartupObject>WhisperJot.Platform.Windows.Worker</StartupObject>
    <AssemblyName>WhisperJot.Core.Tests</AssemblyName>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup><PackageReference Include="xunit.v3" /><Using Include="Xunit" /></ItemGroup>
  <ItemGroup><ProjectReference Include="{escape(str(core / 'WhisperJot.Core.csproj'))}" /></ItemGroup>
</Project>""")
    for item in (win / "global.json", win / "Directory.Packages.props", HERE / "Worker.cs", HERE / "Driver.cs",
                 win / "tests/WhisperJot.Core.Tests/Transcription/FlacEncoderTests.cs"):
        shutil.copy(item, root)
    capture = portable()
    (root / "Capture.cs").write_text(capture)
    # The normal path links the production writer. Only the second class
    # substitutes a partial stream write followed by an exception.
    for name in ("Capture", "Driver"):
        text = (root / f"{name}.cs").read_text()
        text = text.replace("WasapiCapture", "FaultCapture").replace("PcmFileWriter", "ShortWriter")
        (root / f"Fault{name}.cs").write_text(text)
    writer = (core / "Audio/PcmFileWriter.cs").read_text().replace("PcmFileWriter", "ShortWriter")
    write = "_stream.Write(MemoryMarshal.AsBytes(samples));"
    if writer.count(write) != 1:
        raise ValueError("review stream-write fault boundary")
    writer = writer.replace("private float _peakRms;", "internal static int Prefix; private int _calls; private float _peakRms;")
    writer = writer.replace(write, """if (++_calls == 2)
        {
            _stream.Write(MemoryMarshal.AsBytes(samples)[..Prefix]);
            throw new IOException("injected partial write");
        }
        """ + write)
    (root / "ShortWriter.cs").write_text(writer)
    subprocess.run([dotnet, "build", project, "--nologo", "-v:q"], cwd=root, check=True, timeout=120)
    program = [dotnet, root / "bin/Debug/net10.0/WhisperJot.Core.Tests.dll"]
    library = root / "sessions"
    for frames, closed in [(n, False) for n in CUTS] + [(n, True) for n in CLOSED]:
        target = library / f"{'closed' if closed else 'exit'}-{frames:06d}"
        command = [*program, "record", target, str(frames), str(int(closed))]
        if closed:
            normal(command, os.environ, "CLOSED")
        else:
            asyncio.run(stop_at_sink(command, dict(os.environ, JOT_EXIT_FRAMES=str(frames))))
        file, = target.glob("recordings/*/sent.pcm")
        if file.stat().st_size != frames * 2:
            raise RuntimeError(f"missing synthetic PCM at {frames}")
    read = subprocess.run([*program, "recover", library], timeout=60, capture_output=True, text=True)
    observed = [line for line in read.stdout.splitlines() if line.startswith("PCM ")]
    if len(observed) != len(CUTS) + len(CLOSED):
        raise RuntimeError(f"missing Windows observations: {read.stderr[:400]}")
    if read.returncode:
        print("FAIL Windows capture recovery:", [line for line in observed if not line.endswith("ok=True")])
    else:
        print(f"PASS Windows PCM and batch recovery: {len(CUTS)} process exits and {len(CLOSED)} closed controls")
    partial = subprocess.run([*program, "partial", root / "partial"], timeout=45, capture_output=True, text=True)
    if "PCM partial write:" not in partial.stdout:
        raise RuntimeError(f"missing partial-write result: {partial.stderr[:400]}")
    print("FAIL" if partial.returncode else "PASS", partial.stdout.strip())
    return bool(read.returncode or partial.returncode)


if __name__ == "__main__":
    if not set(sys.argv[1:]) <= {"mac", "windows"}:
        raise SystemExit("Expected mac or windows")
    with tempfile.TemporaryDirectory(prefix="jot-durability-") as directory:
        root = Path(directory)
        failed = False
        for platform, run in [("mac", mac), ("windows", windows)]:
            if len(sys.argv) == 1 or platform in sys.argv[1:]:
                failed |= run(fixture(root / platform))
        raise SystemExit(int(failed))
