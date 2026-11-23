// Copyright 2026 Mansour Damanpak
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.System;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>One Dictionary entry as the list shows it.</summary>
public sealed partial class DictionaryRow
{
    // Segoe Fluent Icons: FavoriteStar, FavoriteStarFill.
    private const string StarOutline = "";
    private const string StarFilled = "";

    internal DictionaryRow(DictionaryEntry entry)
    {
        Entry = entry;
        Id = entry.Id.ToString();
        Term = entry.Term;
        StarGlyph = entry.Starred ? StarFilled : StarOutline;
        var learned = entry.Source == DictionarySource.Auto;
        Detail = (entry.Misspelling, learned) switch
        {
            ({ } heard, true) => $"Learned from your edits · heard as \"{heard}\"",
            ({ } heard, false) => $"Heard as \"{heard}\"",
            (null, true) => "Learned from your edits",
            _ => "",
        };
        DetailVisibility = Detail.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        RemoveHelp = learned ? "Learned from your edits; remove it to undo" : "Remove this word";
        CasingLabel = entry.EnforcesCasing ? "Casing on" : "Casing off";
        CasingHelp = entry.EnforcesCasing
            ? $"Always written \"{entry.Term}\", whatever casing the model heard"
            : $"Casing not enforced; turn on to always write \"{entry.Term}\" exactly";
    }

    internal DictionaryEntry Entry { get; }

    public string Id { get; }

    public string Term { get; }

    public string StarGlyph { get; }

    public string Detail { get; }

    public Visibility DetailVisibility { get; }

    public string RemoveHelp { get; }

    public string CasingLabel { get; }

    public string CasingHelp { get; }
}

/// <summary>Add, star, remove, import and export the words every dictation spells right.</summary>
public sealed partial class DictionaryWindow : Window
{
    private readonly DictionaryStore _dictionary;
    private readonly EditLearningCoordinator _learning;
    private readonly LearningStore _evidence;
    private readonly string _exportFileName;
    private List<DictionaryRow> _rows = [];

    public DictionaryWindow(WhisperJotServices services)
    {
        InitializeComponent();
        _dictionary = services.Dictionary;
        _learning = services.Learning;
        _evidence = services.LearningEvidence;
        _exportFileName = DictionaryPresenter.ExportFileName(services.Identity.StorageFolderName);
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        AppWindow.Resize(new SizeInt32(
            (int)((double)Application.Current.Resources["JotDictionaryWidth"] * scale),
            (int)((double)Application.Current.Resources["JotDictionaryHeight"] * scale)));
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        Title = $"{services.Identity.DisplayName} Dictionary";
        _dictionary.Changed += OnDictionaryChanged;
        _evidence.Changed += OnEvidenceChanged;
        Closed += (_, _) =>
        {
            _dictionary.Changed -= OnDictionaryChanged;
            _evidence.Changed -= OnEvidenceChanged;
        };
        Refresh();
        RefreshSkipped();
    }

    private void OnDictionaryChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    private void OnEvidenceChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(RefreshSkipped);

    private void Refresh()
    {
        // The order requests are cut in, so the list shows which words get priority.
        var entries = _dictionary.Prioritized().ToList();
        _rows = entries.ConvertAll(entry => new DictionaryRow(entry));
        Rows.ItemsSource = _rows;
        SummaryLine.Text = entries.Count == 0 ? "No words yet" : DictionaryPresenter.Summary(entries);
        ToolTipService.SetToolTip(SummaryLine, DictionaryPresenter.Help(entries));
    }

    /// <summary>The words auto-learn skips, newest first.</summary>
    private void RefreshSkipped()
    {
        var skipped = _evidence.Load().Declined.Reverse().ToList();
        SkippedButton.Content = $"{skipped.Count} skipped";
        SkippedButton.Visibility = skipped.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        SkippedRows.ItemsSource = skipped;
        AllowAllButton.Visibility = skipped.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        if (skipped.Count == 0)
        {
            SkippedFlyout.Hide();
        }
    }

    private void OnAllow(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.Tag is string term)
        {
            _evidence.Allow(term);
        }
    }

    private void OnAllowAll(object sender, RoutedEventArgs e) => _evidence.AllowAll();

    private DictionaryRow? RowFor(object sender) =>
        (sender as FrameworkElement)?.Tag is string id ? _rows.FirstOrDefault(row => row.Id == id) : null;

    private void OnTermKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            Add();
            e.Handled = true;
        }
    }

    private void OnAdd(object sender, RoutedEventArgs e) => Add();

    private void Add()
    {
        var term = TermBox.Text.Trim();
        var heardAs = HeardAsBox.Text.Trim();
        if (term.Length == 0 || !_dictionary.Add(term, heardAs.Length > 0 ? heardAs : null))
        {
            StatusLine.Text = DictionaryPresenter.Refused(term);
            return;
        }
        TermBox.Text = "";
        HeardAsBox.Text = "";
        if (_dictionary.Entries.FirstOrDefault(entry => entry.Term == term) is { } saved)
        {
            StatusLine.Text = DictionaryPresenter.Stored("Added", saved, heardAs);
        }
    }

    /// <summary>Changes a word or its "heard as" spelling in place, keeping its star and casing.</summary>
    private async void OnEdit(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { } row)
        {
            return;
        }
        var term = new TextBox { Header = "Word or phrase", Text = row.Term };
        var heardAs = new TextBox { Header = "Usually heard as (optional)", Text = row.Entry.Misspelling ?? "" };
        var problem = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Visibility = Visibility.Collapsed,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
        };
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = "Edit this word",
            Content = new StackPanel
            {
                Spacing = (double)Application.Current.Resources["JotSpacingS"],
                Children = { term, heardAs, problem },
            },
            PrimaryButtonText = "Save",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (!_dictionary.Update(row.Entry.Id, term.Text, heardAs.Text))
            {
                // Kept open: what was typed is still there to correct.
                args.Cancel = true;
                problem.Text = _dictionary.Entries.Any(entry => entry.Id == row.Entry.Id)
                    ? DictionaryPresenter.Refused(term.Text)
                    : "This word is no longer in your dictionary";
                problem.Visibility = Visibility.Visible;
            }
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary
            && _dictionary.Entries.FirstOrDefault(entry => entry.Id == row.Entry.Id) is { } saved)
        {
            StatusLine.Text = DictionaryPresenter.Stored("Saved", saved, heardAs.Text);
        }
    }

    private void OnStar(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            _dictionary.ToggleStar(row.Entry.Id);
        }
    }

    private void OnCasing(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            _dictionary.ToggleCasing(row.Entry.Id);
        }
    }

    private void OnRemove(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { } row)
        {
            return;
        }
        if (row.Entry.Source == DictionarySource.Auto)
        {
            _learning.Forget(row.Entry.Id); // also keeps it from being learned again
        }
        else
        {
            _dictionary.Remove(row.Entry.Id);
        }
        StatusLine.Text = $"Removed \"{row.Term}\".";
    }

    private async void OnImport(object sender, RoutedEventArgs e)
    {
        var picker = new FileOpenPicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
        picker.FileTypeFilter.Add(".csv");
        try
        {
            if (await picker.PickSingleFileAsync() is not { } file)
            {
                return;
            }
            var imported = _dictionary.ImportCsv(await FileIO.ReadTextAsync(file));
            StatusLine.Text = imported == 1 ? "Imported 1 word." : $"Imported {imported} words.";
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            StatusLine.Text = $"That file could not be read: {ex.Message}";
        }
    }

    private async void OnExport(object sender, RoutedEventArgs e)
    {
        var picker = new FileSavePicker { SuggestedFileName = _exportFileName };
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
        picker.FileTypeChoices.Add("CSV", [".csv"]);
        try
        {
            if (await picker.PickSaveFileAsync() is not { } file)
            {
                return;
            }
            await FileIO.WriteTextAsync(file, _dictionary.ExportCsv());
            StatusLine.Text = $"Exported to {file.Name}.";
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            StatusLine.Text = $"The file could not be written: {ex.Message}";
        }
    }
}
