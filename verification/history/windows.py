"""Compile the two WinUI row types and refresh decisions against the real Core."""

from pathlib import Path
import shutil
import subprocess
import tempfile
from xml.sax.saxutils import escape

HERE = Path(__file__).resolve().parent
WIN = HERE.parents[1] / "windows"
APP = WIN / "src/WhisperJot.App"
PAGES = APP / "Pages"
TESTS = WIN / "tests/WhisperJot.Core.Tests"


def part(source, first, last):
    if source.count(first) != 1 or source.count(last) != 1:
        raise ValueError(f"review refresh extraction from {first} to {last}")
    return source[source.index(first):source.index(last)]


def binding():
    page = (PAGES / "HistoryPage.xaml.cs").read_text()
    dictionary = (PAGES / "DictionaryPage.xaml.cs").read_text()
    for name, buttons in [("History", ["Copy", "Fix", "Retry", "Delete"]),
                          ("Dictionary", ["Star", "Casing", "Edit", "Remove"])]:
        xaml = (PAGES / f"{name}Page.xaml").read_text()
        for button in buttons:
            match = f'<Button Tag="{{x:Bind Id}}" Click="On{button}"'
            if button == "Retry":
                match += ' IsEnabled="{x:Bind CanRetry}"'
            if xaml.count(match) != 1:
                raise ValueError(f"review the {name} {button} binding")
    if 'x:Key="JotInactiveIconOpacity">0.5<' not in (APP / "Themes/Tokens.xaml").read_text():
        raise ValueError("review the test resource")
    refresh = part(page, "    private async void Refresh()", "        // Its own line: every action")
    barrier = "await Task.Run(() => (Read(query), _services.History.Stats()))"
    if refresh.count(barrier) != 1 or refresh.count("DateTimeOffset.Now") != 1:
        raise ValueError("review the History read barrier")
    refresh = (refresh.replace("async void Refresh", "async Task Refresh")
               .replace(barrier, "await Suspend(Read(query), _services.History.Stats())")
               .replace("DateTimeOffset.Now", "Now") + "    }")
    markup = (PAGES / "HistoryPage.xaml").read_text()
    if ('Click="OnCopy" IsEnabled="{x:Bind HasText}"' not in markup
            or 'TextChanged="OnSearchChanged"' not in markup
            or '_searchDebounce.Tick += (_, _) => Refresh();' not in page):
        raise ValueError("review History copy and debounce wiring")
    copy = part(page, "    private void OnCopy(", "    private async void OnRetry(")
    copy = copy.replace("RoutedEventArgs e", "object e")
    actions_view = part(page, "    private async void OnRetry(", "    /// <summary>What the last action did;")
    shell = (APP / "MainWindow.xaml.cs").read_text()
    if (actions_view.count("Refresh();") != 4 or actions_view.count("_services.RetryQueue.") != 1
            or "_pages.TryGetValue(tag, out var page)" not in shell
            or "void IWindowPage.OnShown() => Refresh();" not in page
            or "EmptyLine.Text = EmptyText(query);" not in page):
        raise ValueError("review cached History page and action lifetimes")
    actions_view = (actions_view.replace("async void OnRetry", "async Task OnRetry")
                    .replace("RoutedEventArgs e", "object e")
                    .replace("_services.RetryQueue.", "Queue.")
                    .replace("Refresh();", "Request(SearchBox.Text);"))
    settings = part(page, "    private void OnSettingsChanged(", "    private void OnFind(")
    if settings.count("DispatcherQueue.TryEnqueue(Refresh)") != 1 or page.count("_services.Settings.Changed += OnSettingsChanged;") != 1:
        raise ValueError("review History settings refresh and pending rows")
    actions_view += settings.replace("TryEnqueue(Refresh)", "TryEnqueue(() => Request(SearchBox.Text))")
    actions_view += "    internal void OnShown() => Request(SearchBox.Text);\n"
    search = part(page, "    private void OnSearchChanged(", "    /// <summary>\n    /// Queries History")
    search = search.replace("AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args", "object sender, object args")
    history_lookup = part(page, "    private HistoryRow? RowFor(", "    /// <summary>\n    /// Opens the transcript")
    dictionary_lookup = part(dictionary, "    private DictionaryRow? RowFor(", "    private void OnTermKeyDown")
    update = part(dictionary, "    private void Refresh()", "        var empty = entries.Count == 0;")
    markup = (PAGES / "DictionaryPage.xaml").read_text()
    actions = []
    for name in ("Import", "Export"):
        if markup.count(f'Click="On{name}"') != 1:
            raise ValueError(f"review the Dictionary {name} binding")
        prefix = f"    private async void On{name}("
        if dictionary.count(prefix) != 1:
            raise ValueError(f"review the Dictionary {name} method")
        body = dictionary.split(prefix)[1].split("\n    }", 1)[0]
        if body.count("        try\n") != 1 or body.count("await picker.") != 1 or body.count("await FileIO.") != 1:
            raise ValueError("review picker and file seams")
        # Replace construction of the native picker. Keep cancellation, file
        # I/O decisions, error handling, store calls and message formatting.
        actions.append(f"    public async Task {name}Async(Picker picker) {{\n" + body[body.index("        try\n"):] + "\n    }\n")
    # Keep the actual asynchronous click handler and deferral. The test
    # dialog chooses when a retry lands and whether to confirm a conflict.
    edit = part(page, "        string? savedText = null;", "        Refresh();\n    }\n\n    private void ShowLearned(")
    barrier = "var result = await Task.Run("
    if (edit.count(barrier) != 1 or edit.count("dialog.PrimaryButtonClick +=") != 1
            or page.count("var original = record.DisplayText;") != 1 or "Text = original," not in page):
        raise ValueError("review the fix dialog and save boundary")
    edit = edit.replace(barrier, "var result = await SaveAsync(")
    undo = part(page, "    private void OnUndoLearned(", "    private void OnLearnedBarClosed(")
    undo = undo.replace("RoutedEventArgs e", "object e")
    edit = ("internal sealed partial class Editor {\n"
            "public async Task FixAsync(HistoryRow row, string draft) {\n"
            "var record = row.Record; var original = record.DisplayText; var dialog = this;\n"
            "var editor = Draft; editor.Text = draft; var hint = Hint;\n" + edit + "    }\n" + undo + "}\n")
    page = (PAGES / "PrivacyPage.xaml.cs").read_text()
    services = (WIN / "src/WhisperJot.Platform.Windows/WhisperJotServices.cs").read_text()
    if 'Click="OnDeleteAllHistory"' not in (PAGES / "PrivacyPage.xaml").read_text():
        raise ValueError("review History deletion binding")
    wipe = part(page, "    private async void OnDeleteAllHistory(", "    private void Say(")
    wipe = wipe.replace("private async void OnDeleteAllHistory(object sender, RoutedEventArgs e)", "public async Task WipeAsync()")
    command = services[services.index("    public (int Stayed, bool EvidenceCleared) DeleteAllHistory()"):].split("\n    }", 1)[0]
    if "LearningEvidence.Reset()" not in command or "_services.DeleteAllHistory()" not in wipe:
        raise ValueError("review evidence reset")
    wipe = "internal sealed partial class Privacy {\n" + wipe + command + "\n    }\n}\n"
    return ("using System.Runtime.InteropServices;\nusing System.Collections.ObjectModel;\nusing System.Globalization;\nusing Microsoft.UI.Xaml;\nusing WhisperJot.Core.Hotkey;\nusing WhisperJot.Core.Presentation;\n"
            "using WhisperJot.Core.History;\nusing WhisperJot.Core.Settings;\nnamespace WhisperJot.App.Pages;\ninternal sealed partial class HistoryPage {\n"
            + refresh + history_lookup + copy + search + actions_view + "}\ninternal sealed partial class DictionaryPage {\n"
            + update + "    }\n" + dictionary_lookup + "".join(actions) + "}\n" + edit + wipe)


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
    (tmp / "Bindings.cs").write_text(binding())
    for item in [WIN / "Directory.Packages.props", WIN / "global.json", TESTS / "History/HistoryFixtures.cs",
                 PAGES / "HistoryRow.cs", PAGES / "DictionaryRow.cs", HERE / "RowTests.cs", HERE.parent / "portability/Feedback.cs",
                 HERE.parent / "deletion/Editor.cs", HERE.parent / "repaste/HistoryCopy.cs",
                 HERE.parent / "evidence/Privacy.cs", HERE.parent / "playback/HistoryActions.cs", TESTS / "Settings/Unreadable.cs"]:
        shutil.copy(item, tmp)
    dotnet = shutil.which("dotnet") or Path.home() / ".dotnet/dotnet"
    return subprocess.run([dotnet, "test", "--project", path, "--minimum-expected-tests", "28"],
                          cwd=tmp, timeout=120).returncode


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="jot-history-") as directory:
        raise SystemExit(run(Path(directory)))
