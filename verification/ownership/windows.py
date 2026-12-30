"""Portable Windows startup checks in isolated .NET 10 processes."""

import asyncio
from collections import Counter
from contextlib import AsyncExitStack, asynccontextmanager
from itertools import permutations, product
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
SRC = WIN / "src"
APP = SRC / "WhisperJot.App"
DOTNET = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"


def bind_activation():
    # Keep Program through protocol maintenance and redirection. The adapters
    # in Activation.cs terminate every platform call inside the fixture.
    program = (APP / "Program.cs").read_text()
    program = program[program.index("internal static class Program"):]
    program = program.replace("private static int Main(", "internal static int Invoke(")
    app = (APP / "App.xaml.cs").read_text()
    window = (APP / "MainWindow.xaml.cs").read_text()
    tags = re.findall(r'<NavigationViewItem Tag="([^"]+)"', (APP / "MainWindow.xaml").read_text())
    if (len(tags) != 8 or "ShowPage(HistoryTag);" not in window
            or "new Dictionary<string, Func<UserControl>>(StringComparer.OrdinalIgnoreCase)" not in window):
        raise ValueError("review window construction and page lookup")
    for tag in tags:
        key = {"history": "HistoryTag", "general": "GeneralTag"}.get(tag, f'"{tag}"')
        if window.count(f"[{key}] = () =>") != 1:
            raise ValueError(f"review page factory: {tag}")
    start = app.index("            if (_instance.GetActivatedEventArgs()")
    initial = app[start:app.index("\n        }", start)]
    route = app[app.index("    private void Open(AppActivationArguments"):
                app.index('    [System.Diagnostics.CodeAnalysis.SuppressMessage', app.index("    private void Show(string?"))]
    show = window[window.index("    public void ShowPage("):].split("\n    }", 1)[0] + "\n    }"
    general, = [line for line in window.splitlines() if "private const string GeneralTag =" in line]
    if (program.count("current.Activated +=") != 1
            or program.index("current.Activated +=") > program.index("AppInstance.FindOrRegisterForKey(")
            or app.index("await _services.StartAsync();") > app.index(initial)):
        raise ValueError("review activation subscription or the startup await")
    return ((HERE / "Activation.cs").read_text().replace("/* entry */", program)
            .replace("/* tags */", ", ".join(f'"{tag}"' for tag in tags))
            .replace("/* initial */", initial)
            .replace("/* route */", route).replace("/* show page */", general + "\n" + show))


def bind_setup():
    page = (APP / "Pages/TranscriptionPage.xaml.cs").read_text()
    methods = []
    for signature in ("    private void SaveAzureResource()", "    private async void SaveKey()"):
        methods.append(page[page.index(signature):].split("\n    }", 1)[0] + "\n    }")
    handlers = "\n".join(methods).replace("async void SaveKey()", "async Task SaveKey()")
    startup = (SRC / "WhisperJot.Platform.Windows/LaunchAtSignIn.cs").read_text()
    startup = startup[startup.index("public sealed class LaunchAtSignIn"):]
    return ((HERE / "Setup.cs").read_text().replace("/* save handlers */", handlers)
            .replace("/* sign in */", startup.replace("Environment.ProcessPath", "FakeProcess.ProcessPath")))


def bind_shutdown():
    tray = (SRC / "WhisperJot.Platform.Windows/TrayIcon.cs").read_text()
    messages = tray[tray.index("            if (message == PInvoke.WM_QUERYENDSESSION)"):
                    tray.index("            if (tray.Handle(message, wParam, lParam))")]
    end = tray[tray.index("    private void EndSession()"):tray.index("    private static bool PumpOne(")]
    app = (APP / "App.xaml.cs").read_text()
    if ("Quit, QuitDeadline, TimeProvider.System," not in app
            or app.index("_services?.BeginTermination();") > app.index("_main?.Close();")
            or app.index("await _services.DisposeAsync().AsTask().WaitAsync(QuitDeadline)") > app.index("_tray?.Dispose();")):
        raise ValueError("review tray lifetime during orderly quit")
    return ((HERE / "Shutdown.cs").read_text().replace("/* messages */", messages)
            .replace("/* end session */", end))


def check_lifetime():
    services = (SRC / "WhisperJot.Platform.Windows/WhisperJotServices.cs").read_text()
    steps = ["var held = DataFolderLock.TryAcquire(layout)", "store = new SettingsStore",
             "await store.WaitForSettingsAsync(", "return new WhisperJotServices(", "History = new HistoryStore",
             "Coordinator.BeginTermination()", "RetryQueue.BeginTermination()", "_lifetime.Cancel()",
             "public async ValueTask DisposeAsync()", "        BeginTermination();", "await Coordinator.PrepareForTerminationAsync()",
             "await startup.Task;", "RetryQueue.Dispose()",
             "_http.Dispose()", "_folderLock.Dispose()"]
    factory = services[services.index("public static async Task<WhisperJotServices> CreateAsync"):services.index("    private WhisperJotServices(")]
    if "held.Dispose();" not in factory or "throw new IOException" not in factory:
        raise ValueError("review startup failure release")
    if any(services.count(item) != 1 for item in steps):
        raise ValueError("review folder acquisition and disposal")
    if [services.index(item) for item in steps] != sorted(services.index(item) for item in steps):
        raise ValueError("review order of ownership and release")
    for path in (APP / "App.xaml.cs", SRC / "WhisperJot.Headless/Program.cs"):
        if "await WhisperJotServices.CreateAsync(" not in path.read_text():
            raise ValueError("review service construction")


def build(directory):
    core = escape(str(SRC / "WhisperJot.Core/WhisperJot.Core.csproj"))
    path = directory / "Probe.csproj"
    path.write_text(f"""<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net10.0</TargetFramework>
    <OutputType>Exe</OutputType>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>
  </PropertyGroup>
  <ItemGroup><ProjectReference Include="{core}" /><None Update="identity.json" CopyToOutputDirectory="Always" /></ItemGroup>
</Project>""")
    for item in (WIN / "global.json", WIN / "Directory.Packages.props", HERE / "Worker.cs", WIN.parent / "shared/identity.json"):
        shutil.copy(item, directory)
    check_lifetime()
    (directory / "Activation.cs").write_text(bind_activation())
    (directory / "Setup.cs").write_text(bind_setup())
    (directory / "Shutdown.cs").write_text(bind_shutdown())
    subprocess.run([DOTNET, "build", path, "--nologo", "-v:q"], cwd=directory, timeout=120, check=True)
    return directory / "bin/Debug/net10.0/Probe.dll"


@asynccontextmanager
async def worker(binary, root):
    child = await asyncio.create_subprocess_exec(
        DOTNET, binary, root, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)

    async def request(command, expected=None):
        if command:
            child.stdin.write((command + "\n").encode())
            await child.stdin.drain()
        reply = (await asyncio.wait_for(child.stdout.readline(), 15)).decode().strip()
        if expected is not None and reply != expected:
            raise AssertionError(f"{command}: expected {expected}, got {reply!r}")
        return reply

    try:
        await request("", "ready")
        yield request
    finally:
        if child.returncode is None:
            child.stdin.close()
        try:
            code = await asyncio.wait_for(child.wait(), 10)
        except asyncio.TimeoutError:
            child.kill()
            await child.wait()
            raise
        if code != 0:
            raise RuntimeError(f"probe process returned {code}")


def transitions(assignment):
    # A bit identifies each holder. Every legal state is reachable by
    # acquiring its occupied roots from the empty state in worker order.
    for mask in range(8):
        holders = [i for i in range(3) if mask & (1 << i)]
        taken = {assignment[i] for i in holders}
        if len(holders) != len(taken):
            continue
        for index, root in enumerate(assignment):
            if index in holders:
                yield holders, index, "leave", "released"
            else:
                yield holders, index, "try", "busy" if root in taken else "owner"


async def replay_graph(binary, directory):
    states, edges = set(), 0
    for assignment in product(("left", "right"), repeat=3):
        async with AsyncExitStack() as stack:
            actors = [await stack.enter_async_context(worker(binary, directory / path)) for path in assignment]
            for holders, i, command, expected in transitions(assignment):
                states.add((assignment, tuple(holders)))
                edges += 1
                for j in holders:
                    await actors[j]("try", "owner")
                await actors[i](command, expected)
                if expected == "owner":
                    await actors[i]("leave", "released")
                for j in holders:
                    if i != j:
                        await actors[j]("leave", "released")
    if len(states) != 44 or edges != 132:
        raise RuntimeError(f"review folder graph {len(states)} {edges}")
    print(f"PASS two-root model: {len(states)} states and {edges} edges checked with independent workers")


async def exclusion(binary, directory):
    # All three processes are ready before the first attempt. The lock
    # acquisition order is controlled, not the OS scheduler.
    root = directory / "common"
    async with worker(binary, root) as a, worker(binary, root) as b, worker(binary, root) as c:
        for first, second, third in permutations([a, b, c]):
            await first("try", "owner")
            await second("try", "busy")
            await third("try", "busy")
            await first("leave", "released")
            await second("try", "owner")
            await third("try", "busy")
            await second("leave", "released")
            await third("try", "owner")
            await third("leave", "released")
        for _ in range(10):
            results = await asyncio.gather(a("try"), b("try"), c("try"))
            if sorted(results) != ["busy", "busy", "owner"]:
                raise RuntimeError(f"concurrent acquisition: {results}")
            await [a, b, c][results.index("owner")]("leave", "released")
        async with worker(binary, directory / "different") as other:
            await a("try", "owner")
            await other("try", "owner")
            await a("leave", "released")
        async with worker(binary, root) as departing:
            await departing("try", "owner")
            await b("try", "busy")
            await departing("exit", "")
        await b("try", "owner")
    print("PASS folder lock: 6 ordered races, 10 concurrent races, independent roots and process exit")


async def handoff(binary, root, mode, reply):
    async with worker(binary, root) as old, worker(binary, root) as new:
        await old("try", "owner")
        await old("begin " + mode + " first", "pending")
        await new("try", "busy")
        await old("leave", "released")
        await new("try", "owner")
        await new("begin " + mode + " next", "pending")
        await new("finish new", "done")
        before = await new("state", "Recovered/new/new/True")
        ended = await old("finish " + reply)
        after = await new("state")
        if ended != "done" and not ended.startswith("disposed "):
            raise RuntimeError(f"missing completion {ended!r}")
        return before, after, ended


async def run(binary, directory):
    await replay_graph(binary, directory)
    await exclusion(binary, directory)
    for mode in ("manual", "drain", "recovery"):
        path = directory / ("control-" + mode)
        async with worker(binary, path) as first, worker(binary, path) as other:
            await first("try", "owner")
            await first("begin " + mode + " first", "pending")
            await other("try", "busy")
            await first("finish old", "done")
            await first("state", "Recovered/old/old/False")
            await first("leave", "released")
            await other("try", "owner")
    print("PASS three completion-before-release controls")
    changed, errors = [], Counter()
    for mode, reply in product(("manual", "drain", "recovery"), ("old", "partial", "timeout")):
        before, after, ended = await handoff(binary, directory / (mode + "-" + reply), mode, reply)
        errors[ended] += 1
        if before != after:
            changed.append(f"{mode}/{reply} → {after}")
    print(f"Folder handoff: 9 delayed responses, {dict(errors)}")
    if changed:
        print("FAIL ownership after handoff:", " | ".join(changed))
    return bool(changed)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-folders-") as folder:
        root = Path(folder)
        binary = build(root)
        status = subprocess.run([DOTNET, binary, "activation"], cwd=root, timeout=30, check=False)
        try:
            failed = asyncio.run(run(binary, root))
        except AssertionError as mismatch:
            print("FAIL Windows ownership:", mismatch)
            failed = True
        raise SystemExit(int(failed or status.returncode != 0))
