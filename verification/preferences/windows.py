"""Compile WinUI setting handlers and the live subscriber against the real settings store."""

from pathlib import Path
import tempfile
import shutil
import subprocess
from xml.etree import ElementTree

from verification.capture.probe import WIN, TESTS, between, project_file
from verification.reopen.probe import replace_once

HERE = Path(__file__).resolve().parent
PAGES = WIN / "src/WhisperJot.App/Pages"
PLATFORM = WIN / "src/WhisperJot.Platform.Windows"


def page(name):
    xaml = ElementTree.parse(PAGES / (name + ".xaml"))
    source = (PAGES / (name + ".xaml.cs")).read_text()
    controls = []
    handlers = []
    for node in xaml.iter():
        key = node.get("{http://schemas.microsoft.com/winfx/2006/xaml}Name")
        if not key:
            continue
        controls.append(f"    internal readonly Control {key} = new();")
        for event in ("Toggled", "SelectionChanged"):
            if handler := node.get(event):
                handlers.append(f"        {key}.Changed = () => {handler}({key}, new());")
    if name == "DictationPage":
        fields = between(source, "    private bool _loading;", "    public DictationPage(")
        body = between(source, "    private void Show()", "    private async void OnDownloadDetector(")
        body += source[source.index("    private void OnToneToggled("):]
    elif name == "GeneralPage":
        fields = between(source, "    private static readonly HotkeyKey[]", "    public GeneralPage(")
        body = source[source.index("    private void Show(SettingsSnapshot"):]
        body = replace_once(body, between(body, "        KeyCaps.Children.Clear();", "    private void OnHotkeyChanged("), "    }\n")
    else:
        fields = between(source, "    private readonly SettingsStore _settings;", "    public AdvancedPage(")
        body = between(source, "    private void Show()", "    private void OnOpenLog(")
        body += source[source.index("    private void Say("):]
        fields = replace_once(fields, "    private readonly string _logFile;", "")
        if xaml.find(".//*[@Click='OnApply']") is None:
            raise ValueError("review Advanced Apply")
    block = source[source.index("    public " + name + "("):source.index("    void IWindowPage.OnShown()")]
    block = replace_once(block, "InitializeComponent();", "\n".join(handlers))
    if name == "GeneralPage":
        block = replace_once(block, "new LaunchAtSignIn(services.Identity)", "services.Startup")
    if name == "AdvancedPage":
        block = replace_once(block, ", string logFile", "")
        block = replace_once(block, "        _logFile = logFile;", "")
    changed = between(source, "    private void OnSettingsChanged(", "    private void Show(") if name != "GeneralPage" else between(
        source, "    private void OnSettingsChanged(", "    private void Show(SettingsSnapshot")
    if name == "DictationPage":
        fields = "    private readonly WhisperJotServices _services;\n" + fields
    return "\n".join(controls) + "\n" + fields + block + changed + body


def subscriber():
    services = (PLATFORM / "WhisperJotServices.cs").read_text()
    for key in ["Settings.Changed += OnSettingsChanged;", "_retentionDays = settings.AudioRetentionDays;"]:
        if services.count(key) != 1:
            raise ValueError(f"review subscriber: {key}")
    effect = between(services, "    private void OnSettingsChanged(", "        var before = Interlocked.Exchange(ref _lastSettings,")
    sweep = between(services, "    private void PurgeExpiredAudio()", "    /// <summary>\n    /// Checks <paramref")
    sweep = replace_once(sweep, "_ = Task.Run(() =>", "Sweeps.Enqueue(() =>")
    sweep = replace_once(sweep, "}, CancellationToken.None);", "});")
    hook = (PLATFORM / "KeyboardHook.cs").read_text()
    setters = between(hook, "    public void SetKey(", "    /// <summary>Publishes Esc and lock ownership")
    return effect + "    }\n" + sweep + setters


def retention():
    page = (PAGES / "PrivacyPage.xaml.cs").read_text()
    view = ElementTree.parse(PAGES / "PrivacyPage.xaml")
    if view.find(".//*[@SelectionChanged='OnRetentionChanged']") is None:
        raise ValueError("review the retention picker binding")
    options = between(page, "    private static readonly (string Label, int Days)[] StandardRetentions", "    private readonly WhisperJotServices")
    populate = between(page, "        foreach (var (label, days)", "        Show();")
    methods = between(page, "    private void ShowRetention(", "    private void OnOpenDataFolder(")
    return options + """
    internal RetentionPickerPage(WhisperJotServices services)
    {
        _services = services;
        RetentionPicker.Changed = () => OnRetentionChanged(RetentionPicker, new());
        _loading = true;
""" + populate + """
        ShowRetention(services.Settings.Current.AudioRetentionDays);
    }
""" + methods


def run(tmp):
    path = project_file(tmp)
    shutil.copy(TESTS / "Settings/Unreadable.cs", tmp)
    code = (HERE / "Adapters.cs").read_text()
    for name in ("DictationPage", "GeneralPage", "AdvancedPage"):
        code = replace_once(code, f"/* {name} */", page(name))
    code = replace_once(code, "/* retention */", retention())
    service = (PLATFORM / "WhisperJotServices.cs").read_text()
    guarded = between(service, "    public bool HasKeyOrUnknown(", "    /// <summary>The files the user imported.")
    guarded = replace_once(guarded, "Log.KeyCheckFailed(_log, e);", "Assert.Equal(1312, e.NativeErrorCode);")
    for caller in ("PrivacyPage", "TranscriptionPage"):
        page_source = (PAGES / (caller + ".xaml.cs")).read_text()
        if ".HasKeyOrUnknown(" not in page_source or ".Secrets.Has(" in page_source:
            raise ValueError(f"review credential reads in {caller}")
    code = replace_once(code, "/* key presence */", guarded)
    (tmp / "Adapters.cs").write_text(replace_once(code, "/* subscriber */", subscriber()))
    shutil.copy(HERE / "PreferenceTests.cs", tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "10"],
                          cwd=tmp, timeout=150).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-settings-") as directory:
        raise SystemExit(run(Path(directory)))
