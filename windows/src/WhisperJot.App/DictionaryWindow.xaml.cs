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
    private List<DictionaryRow> _rows = [];

    public DictionaryWindow(WhisperJotServices services)
    {
        InitializeComponent();
        _dictionary = services.Dictionary;
        _learning = services.Learning;
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        AppWindow.Resize(new SizeInt32(
            (int)((double)Application.Current.Resources["JotDictionaryWidth"] * scale),
            (int)((double)Application.Current.Resources["JotDictionaryHeight"] * scale)));
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        Title = $"{services.Identity.DisplayName} Dictionary";
        _dictionary.Changed += OnDictionaryChanged;
        Closed += (_, _) => _dictionary.Changed -= OnDictionaryChanged;
        Refresh();
    }

    private void OnDictionaryChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    private void Refresh()
    {
        _rows = _dictionary.Entries
            .OrderByDescending(entry => entry.Starred)
            .ThenByDescending(entry => entry.CreatedAt)
            .Select(entry => new DictionaryRow(entry))
            .ToList();
        Rows.ItemsSource = _rows;
        if (_rows.Count == 0)
        {
            StatusLine.Text = "No words yet.";
        }
    }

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
        if (term.Length == 0)
        {
            StatusLine.Text = "Type a word or phrase first.";
            return;
        }
        if (_dictionary.Add(term, heardAs.Length > 0 ? heardAs : null))
        {
            TermBox.Text = "";
            HeardAsBox.Text = "";
            StatusLine.Text = $"Added \"{term}\".";
        }
        else
        {
            StatusLine.Text = $"\"{term}\" is already there, or too long.";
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
        var picker = new FileSavePicker { SuggestedFileName = "dictionary" };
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
