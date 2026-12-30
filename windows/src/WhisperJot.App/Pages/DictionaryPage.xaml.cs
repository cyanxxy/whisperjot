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

using System.Collections.ObjectModel;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;
using Windows.System;
using WhisperJot.App.Controls;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>Add, star, remove, import and export the words every dictation spells right.</summary>
public sealed partial class DictionaryPage : UserControl, IWindowPage
{
    private readonly DictionaryStore _dictionary;
    private readonly EditLearningCoordinator _learning;
    private readonly LearningStore _evidence;
    private readonly string _exportFileName;
    private readonly nint _window;
    private readonly ObservableCollection<DictionaryRow> _rows = new();

    /// <param name="services">The app's services.</param>
    /// <param name="window">The window the file pickers open over.</param>
    public DictionaryPage(WhisperJotServices services, nint window)
    {
        InitializeComponent();
        _window = window;
        _dictionary = services.Dictionary;
        _learning = services.Learning;
        _evidence = services.LearningEvidence;
        _exportFileName = DictionaryPresenter.ExportFileName(services.Identity.StorageFolderName);
        Rows.ItemsSource = _rows;
        Refresh();
        RefreshSkipped();
        _dictionary.Changed += OnDictionaryChanged;
        _evidence.Changed += OnEvidenceChanged;
    }

    void IWindowPage.OnShown()
    {
        Refresh();
        RefreshSkipped();
    }

    void IWindowPage.OnClosed()
    {
        _dictionary.Changed -= OnDictionaryChanged;
        _evidence.Changed -= OnEvidenceChanged;
    }

    private void OnDictionaryChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    private void OnEvidenceChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(RefreshSkipped);

    private void Refresh()
    {
        // The order requests are cut in, so the list shows which words get priority.
        var entries = _dictionary.Prioritized().ToList();
        // A word added, starred or removed moves on its own, and the scroll position stays.
        RowSync.Apply(_rows, entries.ConvertAll(entry => new DictionaryRow(entry)), row => row.Id, (shown, read) => shown.Entry == read.Entry);
        var empty = entries.Count == 0;
        if (empty && EmptyPanel.Visibility == Visibility.Collapsed)
        {
            Motion.Pop(EmptyTile);
        }
        EmptyPanel.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        SummaryLine.Text = entries.Count == 0 ? "No words yet" : DictionaryPresenter.Summary(entries);
        ToolTipService.SetToolTip(SummaryLine, DictionaryPresenter.Help(entries));
    }

    /// <summary>The words learning skips, newest first.</summary>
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
            if (!_evidence.Allow(term))
            {
                Say("The change to skipped words could not be saved.", InfoBarSeverity.Error);
            }
        }
    }

    private void OnAllowAll(object sender, RoutedEventArgs e)
    {
        if (!_evidence.AllowAll())
        {
            Say("The change to skipped words could not be saved.", InfoBarSeverity.Error);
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
        if (term.Length == 0 || !_dictionary.Add(term, heardAs.Length > 0 ? heardAs : null))
        {
            Say(DictionaryPresenter.Refused(term), InfoBarSeverity.Warning);
            return;
        }
        if (!SaveDictionary())
        {
            return;
        }
        TermBox.Text = "";
        HeardAsBox.Text = "";
        if (_dictionary.Entries.FirstOrDefault(entry => entry.Term == term) is { } saved)
        {
            Say(DictionaryPresenter.Stored("Added", saved, heardAs), InfoBarSeverity.Success);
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
            XamlRoot = XamlRoot,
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
                    : "This word is no longer in your Dictionary";
                problem.Visibility = Visibility.Visible;
            }
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary
            && SaveDictionary()
            && _dictionary.Entries.FirstOrDefault(entry => entry.Id == row.Entry.Id) is { } saved)
        {
            Say(DictionaryPresenter.Stored("Saved", saved, heardAs.Text), InfoBarSeverity.Success);
        }
    }

    private void OnStar(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            _dictionary.ToggleStar(row.Entry.Id);
            SaveDictionary();
        }
    }

    private void OnCasing(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            _dictionary.ToggleCasing(row.Entry.Id);
            SaveDictionary();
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
            if (!_learning.Forget(row.Entry.Id))
            {
                Say("The removal could not be saved. Check your Dictionary and skipped words.", InfoBarSeverity.Error);
                return;
            }
        }
        else
        {
            _dictionary.Remove(row.Entry.Id);
            if (!SaveDictionary())
            {
                return;
            }
        }
        Say($"Removed \"{row.Term}\".", InfoBarSeverity.Informational);
    }

    private bool SaveDictionary()
    {
        if (_dictionary.TrySave())
        {
            return true;
        }
        Say("Your Dictionary changed in this window, but the change could not be saved to disk.", InfoBarSeverity.Error);
        return false;
    }

    private async void OnImport(object sender, RoutedEventArgs e)
    {
        var picker = new FileOpenPicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, _window);
        picker.FileTypeFilter.Add(".csv");
        // Excel's "Unicode Text" export.
        picker.FileTypeFilter.Add(".txt");
        picker.FileTypeFilter.Add(".tsv");
        try
        {
            if (await picker.PickSingleFileAsync() is not { } file)
            {
                return;
            }
            // Bytes, not ReadTextAsync: that refuses the old Windows code page.
            if (DictionaryStore.DecodeCsv((await FileIO.ReadBufferAsync(file)).ToArray()) is not { } csv)
            {
                Say("That file could not be read: its text encoding is not one this app knows.", InfoBarSeverity.Error);
                return;
            }
            var (imported, leftOut, saved) = _dictionary.ImportCsv(csv);
            if (!saved)
            {
                Say("The import could not be saved. Keep the file and try importing it again.", InfoBarSeverity.Error);
                return;
            }
            var summary = imported == 1 ? "Imported 1 word." : $"Imported {imported} words.";
            Say(leftOut > 0 ? $"{summary} Import the file again for {leftOut} more." : summary, InfoBarSeverity.Success);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            Say($"That file could not be read: {ex.Message}", InfoBarSeverity.Error);
        }
    }

    private async void OnExport(object sender, RoutedEventArgs e)
    {
        var picker = new FileSavePicker { SuggestedFileName = _exportFileName };
        WinRT.Interop.InitializeWithWindow.Initialize(picker, _window);
        picker.FileTypeChoices.Add("CSV", [".csv"]);
        try
        {
            if (await picker.PickSaveFileAsync() is not { } file)
            {
                return;
            }
            // The default overload can inherit a UTF-16 BOM (FileIO.WriteTextAsync, 2026-12-30).
            await FileIO.WriteTextAsync(file, _dictionary.ExportCsv(), UnicodeEncoding.Utf8);
            Say($"Exported to {file.Name}.", InfoBarSeverity.Success);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            Say($"The file could not be written: {ex.Message}", InfoBarSeverity.Error);
        }
    }

    private void Say(string message, InfoBarSeverity severity) => Dialogs.Say(NoteBar, message, severity);
}
