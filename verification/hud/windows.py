"""Compile the WinUI display, timer, placement and tap code with deterministic adapters."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.etree import ElementTree

from verification.capture.probe import WIN, between, project_file

HERE = Path(__file__).resolve().parent
APP = WIN / "src/WhisperJot.App"


def source():
    view = (APP / "PillWindow.xaml.cs").read_text()
    services = (WIN / "src/WhisperJot.Platform.Windows/WhisperJotServices.cs").read_text()
    xaml = ElementTree.parse(APP / "PillWindow.xaml")
    nodes = {n.get("{http://schemas.microsoft.com/winfx/2006/xaml}Name"): n for n in xaml.iter()}
    if nodes["Root"].get("Tapped") != "OnTapped" or len(nodes["Meter"]) != 5:
        raise ValueError("review tap and meter layout")
    controls = "\n".join(f"    private readonly UIElement {name} = new();" for name in nodes if name)
    fields = between(view, "    private readonly HeldBackgroundNotice", "    public PillWindow(")
    actions = between(services, "    public void StartHandsFree()", "    /// <summary>The hook thread's intents")
    timers = between(view, "        _dismissTimer = DispatcherQueue.CreateTimer();", "        settings.Changed +=")
    startup = between(view, "        DispatcherQueue.TryEnqueue(() =>\n        {\n            Rest();",
                      "    private static double Token(")
    handlers = view[view.index("    private void OnSettingsChanged("):]
    if handlers.count("TimeProvider.System") != 7 or "_dismissTimer.Tick +=" not in timers:
        raise ValueError("review timer ownership")
    handlers = handlers.replace("TimeProvider.System", "_clock")
    code = (HERE / "Windows.cs").read_text()
    for key, value in [("fields", fields), ("actions", actions), ("controls", controls),
                       ("timers", timers + startup), ("handlers", handlers)]:
        marker = f"/* {key} */"
        if code.count(marker) != 1:
            raise ValueError(marker)
        code = code.replace(marker, value)
    return code


def run(tmp):
    path = project_file(tmp)
    (tmp / "Display.cs").write_text(source())
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "6"],
                          cwd=tmp, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-hud-win-") as directory:
        raise SystemExit(run(Path(directory)))
