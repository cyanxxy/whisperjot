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
using System.Globalization;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;
using WhisperJot.App.Controls;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App.Pages;

/// <summary>Past dictations by day, searchable, with Copy, Fix, Retry and Delete.</summary>
public sealed partial class HistoryPage : UserControl, IWindowPage
{
    private readonly WhisperJotServices _services;
    private readonly DispatcherQueueTimer _searchDebounce;
    private ObservableCollection<HistoryRow> _rows = new();
    private int _refreshGeneration;
    /// <summary>The search the rows on screen answer.</summary>
    private string _shownQuery = "";
    /// <summary>What the open "Learned" bar would undo.</summary>
    private LearnedWords? _shownLearned;
    private bool _closed;

    public HistoryPage(WhisperJotServices services)
    {
        InitializeComponent();
        _services = services;
        Rows.ItemsSource = _rows;
        _searchDebounce = DispatcherQueue.CreateTimer();
        _searchDebounce.Interval = TimeSpan.FromMilliseconds((double)Application.Current.Resources["JotSearchDebounceMilliseconds"]);
        _searchDebounce.IsRepeating = false;
        _searchDebounce.Tick += (_, _) => Refresh();
        _services.History.Changed += OnHistoryChanged;
        _services.Settings.Changed += OnSettingsChanged;
    }

    /// <summary>Read again whenever it comes into view: "Today" and "Ready to paste" age while the window is away.</summary>
    void IWindowPage.OnShown() => Refresh();

    void IWindowPage.OnClosed()
    {
        _closed = true;
        _searchDebounce.Stop();
        _services.History.Changed -= OnHistoryChanged;
        _services.Settings.Changed -= OnSettingsChanged;
    }

    private void OnHistoryChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    /// <summary>The empty list names the dictation key, which General can change while this is open.</summary>
    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(() =>
    {
        EmptyLine.Text = EmptyText(_shownQuery);
    });

    private string EmptyText(string query) =>
        HistoryRowPresenter.Empty(query, _services.Settings.Current.HotkeyKey.DisplayName());

    private void OnFind(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        SearchBox.Focus(FocusState.Keyboard);
        args.Handled = true;
    }

    private void OnSearchChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        // What the last action did is no longer what the user is looking at.
        Say("", InfoBarSeverity.Informational);
        _searchDebounce.Stop();
        _searchDebounce.Start();
    }

    /// <summary>
    /// Queries History off the UI thread and shows what changed. A newer
    /// refresh (a keystroke, a new dictation) supersedes one still running.
    /// </summary>
    private async void Refresh()
    {
        if (_closed)
        {
            return;
        }
        var generation = ++_refreshGeneration;
        var query = SearchBox.Text.Trim();
        var (rows, stats) = await Task.Run(() => (Read(query), _services.History.Stats()));
        if (generation != _refreshGeneration || _closed)
        {
            return;
        }
        ShowRows(rows, query);
        ShowStats(stats);
    }

    /// <summary>The rows for a search, each first of a day carrying its day. Reads the disk.</summary>
    private List<HistoryRow> Read(string query)
    {
        var now = DateTimeOffset.Now;
        var rows = new List<HistoryRow>();
        string? lastDay = null;
        var chosen = _services.Settings.Current.TranscriptionProvider;
        foreach (var record in _services.History.Records(query.Length == 0 ? null : query))
        {
            var day = HistoryRowPresenter.Day(record.StartedAt.ToLocalTime(), now, CultureInfo.CurrentCulture);
            rows.Add(new HistoryRow(record, day == lastDay ? "" : day, now, chosen));
            lastDay = day;
        }
        return rows;
    }

    private void ShowRows(List<HistoryRow> rows, string query)
    {
        if (query == _shownQuery)
        {
            // A dictation landing or a row deleted animates, and the scroll position stays.
            RowSync.Apply(_rows, rows, row => row.Id, (shown, read) => shown.ReadsAs(read));
        }
        else
        {
            // A different search is a different list.
            _rows = new ObservableCollection<HistoryRow>(rows);
            Rows.ItemsSource = _rows;
            _shownQuery = query;
        }
        // Its own line: every action ends in a refresh, which must not blank
        // what the action just said.
        EmptyLine.Text = EmptyText(query);
        var empty = _rows.Count == 0;
        if (empty && EmptyPanel.Visibility == Visibility.Collapsed)
        {
            Motion.Pop(EmptyBars);
        }
        EmptyPanel.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        // A fresh start has nothing to count.
        StatsRow.Visibility = empty && query.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void ShowStats(HistoryStats stats)
    {
        WordsStat.Text = stats.TotalWords.ToString("N0", CultureInfo.CurrentCulture);
        DictationsStat.Text = stats.TotalDictations.ToString("N0", CultureInfo.CurrentCulture);
        SpeedStat.Text = stats.AverageWordsPerMinute > 0 ? stats.AverageWordsPerMinute.ToString("N0", CultureInfo.CurrentCulture) : "—";
    }

    private HistoryRow? RowFor(object sender) =>
        (sender as FrameworkElement)?.Tag is string id ? _rows.FirstOrDefault(row => row.Id == id) : null;

    /// <summary>
    /// Opens the transcript for correcting. A saved fix replaces the text in
    /// History and, with Learn words from my fixes on, teaches the Dictionary
    /// the names and terms it corrected.
    /// </summary>
    private async void OnFix(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { HasText: true } row)
        {
            return;
        }
        var original = row.Record.DisplayText;
        var editor = new TextBox
        {
            Text = original,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            Height = (double)Application.Current.Resources["JotFixEditorHeight"],
        };
        ScrollViewer.SetVerticalScrollBarVisibility(editor, ScrollBarVisibility.Auto);
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            Title = "Fix this dictation",
            Content = new StackPanel
            {
                Spacing = (double)Application.Current.Resources["JotSpacingS"],
                Children =
                {
                    editor,
                    new TextBlock
                    {
                        Text = "Fix the words it got wrong. Names and terms you correct are added to your Dictionary.",
                        TextWrapping = TextWrapping.Wrap,
                        Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
                    },
                },
            },
            PrimaryButtonText = "Save",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary)
        {
            return;
        }
        var fixedText = editor.Text.Trim();
        if (fixedText.Length == 0 || fixedText == original)
        {
            return;
        }
        // A retry can finish while the dialog is open. Saving still lets the
        // user's version win, but only once they know it replaces new text.
        var current = await Task.Run(() => SessionMetaFile.TryRead(row.Record.Folder) is { } meta
            ? DictationRecord.From(meta, row.Record.Folder).DisplayText
            : original);
        if (current != original)
        {
            if (fixedText == current)
            {
                return;
            }
            if (!await Dialogs.ConfirmAsync(
                    XamlRoot, "This text changed while you were editing",
                    "A retry finished and replaced it. Save your version over the new text?", "Save mine", "Keep the new text"))
            {
                Say("Kept the new text; your edit wasn't saved.", InfoBarSeverity.Informational);
                return;
            }
        }
        var (saved, learned) = await Task.Run(() =>
        {
            if (!_services.History.UpdateTranscript(row.Record, fixedText))
            {
                return (false, (LearnedWords?)null);
            }
            return (true, _services.Learning.LearnFromFix(original, fixedText));
        });
        if (!saved)
        {
            Say("Couldn't save that fix; the original text is unchanged.", InfoBarSeverity.Error);
            return;
        }
        Say("Saved.", InfoBarSeverity.Success);
        if (learned is not null)
        {
            ShowLearned(learned);
        }
        Refresh();
    }

    private void ShowLearned(LearnedWords learned)
    {
        // A second fix while the bar is up joins the first, whose Undo is here.
        _shownLearned = _shownLearned?.Merging(learned) ?? learned;
        LearnedBar.Title = LearnedNotice.Title(_shownLearned);
        LearnedBar.Message = LearnedNotice.Message(_shownLearned);
        LearnedBar.IsOpen = true;
    }

    private void OnUndoLearned(object sender, RoutedEventArgs e)
    {
        if (_shownLearned is { } learned)
        {
            _shownLearned = null;
            var undone = _services.Learning.Undo(learned);
            Say(LearnedNotice.Undone(undone), InfoBarSeverity.Informational);
        }
        LearnedBar.IsOpen = false;
    }

    private void OnLearnedBarClosed(InfoBar sender, InfoBarClosedEventArgs args) => _shownLearned = null;

    private void OnCopy(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { HasText: true } row)
        {
            return;
        }
        var package = new DataPackage();
        package.SetText(row.Record.DisplayText);
        try
        {
            Clipboard.SetContent(package);
            IconFeedback.Confirm(sender);
        }
        catch (COMException)
        {
            Say("Another program is using the clipboard; try again in a moment.", InfoBarSeverity.Warning);
        }
    }

    private async void OnRetry(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { } row || sender is not Button button)
        {
            return;
        }
        button.IsEnabled = false;
        Say("Retrying…", InfoBarSeverity.Informational);
        RetryOutcome outcome;
        try
        {
            outcome = await _services.RetryQueue.RetrySingleAsync(row.Record);
        }
        catch (ObjectDisposedException)
        {
            return; // the app is quitting
        }
        finally
        {
            // The list may have given this button to another row meanwhile.
            button.IsEnabled = RowFor(button)?.CanRetry ?? true;
        }
        var (message, severity) = outcome switch
        {
            RetryOutcome.Recovered => ("Transcribed.", InfoBarSeverity.Success),
            RetryOutcome.RecoveredPartly => ("Transcribed, but some words may still be missing.", InfoBarSeverity.Warning),
            RetryOutcome.QueuedForNetwork or RetryOutcome.WaitingForOriginalService or RetryOutcome.Offline =>
                (HistoryRowPresenter.OfflineNotice(outcome), InfoBarSeverity.Informational),
            RetryOutcome.Blocked => ("Your service refused it; check your key in Transcription.", InfoBarSeverity.Error),
            RetryOutcome.Failed or RetryOutcome.FailedKeptText => ("That didn't work; the details are on the row.", InfoBarSeverity.Error),
            RetryOutcome.KeptCorrection => ("Kept your fix; the retry finished after you edited it.", InfoBarSeverity.Informational),
            RetryOutcome.AudioGone or RetryOutcome.AudioGoneKeptText =>
                ("The recording is no longer kept, so it can't be retried.", InfoBarSeverity.Warning),
            RetryOutcome.Busy or RetryOutcome.InFlight => ("Busy with another retry; try again in a moment.", InfoBarSeverity.Informational),
            RetryOutcome.SaveFailed => ("Could not save the new transcript. The recording is still in History. Try again.", InfoBarSeverity.Error),
            RetryOutcome.TryAgainLater =>
                ("Another program has this dictation open; the recording is safe, try again in a moment.", InfoBarSeverity.Warning),
            RetryOutcome.FromNewerVersion => ("A newer version of the app saved this dictation; retry it there.", InfoBarSeverity.Warning),
            _ => ("", InfoBarSeverity.Informational),
        };
        Say(message, severity);
        Refresh();
    }

    private void OnDelete(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            Say(
                _services.History.Delete(row.Id, removeFolder: true) switch
                {
                    HistoryDeletion.InUse => "Another program has this recording open, so it wasn't deleted. Try again in a moment.",
                    HistoryDeletion.RowLeft => "The recording is deleted; its row goes away the next time the app starts.",
                    _ => "",
                },
                InfoBarSeverity.Warning);
            Refresh();
        }
    }

    /// <summary>What the last action did; empty clears it.</summary>
    private void Say(string message, InfoBarSeverity severity) => Dialogs.Say(NoteBar, message, severity);
}
