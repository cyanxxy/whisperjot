"""Compile the managed device loop and its normal caller against a scripted endpoint."""

from pathlib import Path
import shutil
import subprocess
import tempfile

from verification.capture.probe import WIN, between, managed_pump, project_file

HERE = Path(__file__).resolve().parent


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f"review Windows device boundary: {old}")
    return text.replace(old, new)


def binding():
    s = (WIN / "src/WhisperJot.Platform.Windows/WasapiCapture.cs").read_text()
    constants = between(s, "    private const int LevelWindowFrames", "    private static readonly StrategyBasedComWrappers")
    fields = between(s, "    private readonly ILogger _log;", "    private unsafe bool Pump(Stream stream)")
    thread = between(fields, "        _captureThread = new Thread", "        _captureThread.Start();")
    fields = replace_once(fields, thread + "        _captureThread.Start();",
                          "        _captureThread = Thread.CurrentThread;\n        Dispatch = CaptureLoop;")
    fields = replace_once(fields, "TimeSpan.FromMilliseconds(StartTimeoutMilliseconds), _time",
                         "TimeSpan.FromMilliseconds(StartTimeoutMilliseconds), Endpoint.StartClock")
    native = between(fields, "        var com = PInvoke.CoInitializeEx", "        var rebuilds = 0;")
    fields = replace_once(fields, native, "")
    fields = replace_once(fields, "                if (com.Succeeded)\n                {\n"
                          "                    PInvoke.CoUninitialize();\n                }", "")
    if fields.count("Stream.Open(this)") != 2 or fields.count("Stream?") != 2:
        raise ValueError("review initial and recovery opens")
    fields = fields.replace("Stream.Open(this)", "Endpoint.Open()").replace("Stream?", "Device?")
    fields = replace_once(fields, "Task.Delay(wait, _time)", "Endpoint.WaitForRetry(Task.Delay(wait, _time), wait)")
    writer = between(s, "    private void QueueGap()", "    /// <summary>One open WASAPI")
    writer = replace_once(writer, "writer.Write(samples);", "Endpoint.BeforeWrite();\n                    writer.Write(samples);")
    logs = s[s.index("    private static partial class Log"):]
    classify = between(s, "        private static AudioCaptureException Classify(", "        /// <remarks>\n        /// Never throws:")
    body = constants + fields + managed_pump(s) + writer + classify + logs
    body = replace_once(body, "ArrayPool<short>.Shared.Rent(", "Endpoint.Rent(")
    if body.count("ArrayPool<short>.Shared.Return(") != 2:
        raise ValueError("review packet returns on admission and refusal")
    body = body.replace("ArrayPool<short>.Shared.Return(", "Endpoint.Return(")
    if any(fragment in body for fragment in ("PInvoke", "unsafe", "new Thread(", ".Start();", "Windows.Win32")):
        raise ValueError("review the device boundary")
    return replace_once((HERE / "Endpoint.cs").read_text(), "/* binding */", body)


def lifetime():
    source = (WIN / "src/WhisperJot.Platform.Windows/WasapiCapture.cs").read_text()
    stream = between(source, "    private sealed unsafe class Stream", "    private static partial class Log")
    setup = between(stream, "                enumerator = MMDeviceEnumerator.", "                if (@event.IsNull)")
    previous = -1
    for call in ("CreateInstance<IMMDeviceEnumerator>", "GetDefaultAudioEndpoint(", "Activate(",
                 "client.Initialize(", "PInvoke.CreateEvent("):
        if setup.count(call) != 1 or setup.index(call) <= previous:
            raise ValueError(f"review stream setup: {call}")
        previous = setup.index(call)
    stream = replace_once(stream, setup, """                enumerator = script.Acquire(Step.Enumerator);
                device = script.Acquire(Step.Device);
                client = script.Acquire(Step.Client);
                script.Visit(Step.Initialize);
                @event = script.CreateEvent();
""")
    for old, new in [
        ("sealed unsafe class", "sealed class"),
        ("public static Stream Open(WasapiCapture owner)", "public static Stream Open(Script script)"),
        ("owner.OpenAbandoned", "script.Abandoned"),
        ("client.SetEventHandle(@event);", "script.Visit(Step.Register);"),
        ("var captureId = typeof(IAudioCaptureClient).GUID;", ""),
        ("client.GetService(&captureId, out var raw);", "var raw = script.Acquire(Step.Raw);"),
        ("(IAudioCaptureClient)ComWrappers.GetOrCreateObjectForComInstance((nint)raw, CreateObjectFlags.None)",
         "script.Acquire(Step.Capture)"),
        ("Marshal.Release((nint)raw);", "raw.FinalRelease();"),
        ("PInvoke.CloseHandle(@event);", "@event.Close();"),
        ("PInvoke.CloseHandle(Event);", "Event.Close();"),
        ("HRESULT.E_ACCESSDENIED.Value", "-2"),
        ("comObject is ComObject wrapper", "comObject is Claim wrapper"),
    ]:
        stream = replace_once(stream, old, new)
    for symbol in ("IMMDeviceEnumerator", "IMMDevice", "IAudioClient", "IAudioCaptureClient"):
        stream = stream.replace(symbol, "Claim")
    stream = stream.replace("HANDLE", "Handle")
    if any(fragment in stream for fragment in ("PInvoke.", "Marshal.", "unsafe", "ComWrappers")):
        raise ValueError("review native allocation boundary")
    return replace_once((HERE / "Lifetime.cs").read_text(), "/* stream */", stream)


def run(tmp):
    project = project_file(tmp)
    harness = tmp / "CoordinatorHarness.cs"
    code = replace_once(harness.read_text(), "bool noiseHandling = false,",
                        "IAudioCapture? device = null, bool noiseHandling = false,")
    code = replace_once(code, "() => Capture, transcriptionOverride", "() => device ?? Capture, transcriptionOverride")
    code = replace_once(code, "public bool HoldPublications", """public TaskCompletionSource Paused { get; } =
        new(TaskCreationOptions.RunContinuationsAsynchronously);
    public bool HoldPublications""")
    code = replace_once(code, "_paused.Enqueue((d, state));", "_paused.Enqueue((d, state));\n            Paused.TrySetResult();")
    harness.write_text(code)
    (tmp / "Endpoint.cs").write_text(binding())
    (tmp / "Lifetime.cs").write_text(lifetime())
    shutil.copy(HERE / "RecoveryTests.cs", tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", project, "--minimum-expected-tests", "13"], cwd=tmp).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-reopen-") as directory:
        raise SystemExit(run(Path(directory)))
