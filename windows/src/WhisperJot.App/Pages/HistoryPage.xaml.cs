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

    // A cached page can name a different Retry destination after a settings change.
    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    private string EmptyText(string query) =>
        HistoryRowPresenter.Empty(query, _services.Settings.Current.HotkeyKey.DisplayName());

    private void OnFind(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        SearchBox.Focus(FocusState.Keyboard);
        args.Handled = true;
    }

    private void OnSearchChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        // Invalidate reads immediately, including during the debounce interval.
        _refreshGeneration++;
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
        var chosen = _services.CaptureSelection();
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

    // A row can still be on screen between a write and the next refresh.
    private DictationRecord? CurrentRecord(HistoryRow row) =>
        !_closed && _services.History.Find(row.Id) is { } current && current.Folder == row.Record.Folder
            ? current : null;

    /// <summary>
    /// Opens the transcript for correcting. A saved fix replaces the text in
    /// History and, with Learn words from my fixes on, teaches the Dictionary
    /// the names and terms it corrected.
    /// </summary>
    private async void OnFix(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { HasText: true } row || CurrentRecord(row) is not { DisplayText.Length: > 0 } record)
        {
            return;
        }
        var original = record.DisplayText;
        var hint = new TextBlock
        {
            Text = "Fix the words it got wrong. With learning on, corrected names and terms go into your Dictionary.",
            TextWrapping = TextWrapping.Wrap,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
        };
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
                Children = { editor, hint },
            },
            PrimaryButtonText = "Save",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };
        string? savedText = null;
        // WinUI ContentDialog.PrimaryButtonClick, Microsoft Learn 2026-12-30.
        // Defer dismissal until the write finishes. Cancel keeps the same draft.
        dialog.PrimaryButtonClick += async (_, args) =>
        {
            var fixedText = editor.Text.Trim();
            if (fixedText.Length == 0 || fixedText == record.DisplayText)
            {
                return;
            }
            var deferral = args.GetDeferral();
            editor.IsReadOnly = true;
            try
            {
                var result = await Task.Run(() => _services.History.SaveCorrection(record, fixedText));
                if (result.Conflict is { } current)
                {
                    if (current.DisplayText == fixedText)
                    {
                        return;
                    }
                    record = current;
                    hint.Text = "This dictation changed while you were editing. Save your version over the new text?";
                    dialog.PrimaryButtonText = "Save mine";
                    dialog.CloseButtonText = "Keep the new text";
                    args.Cancel = true;
                    return;
                }
                if (!result.Saved)
                {
                    hint.Text = "Couldn't save this fix. Try again or copy your draft before closing.";
                    args.Cancel = true;
                    return;
                }
                savedText = fixedText;
            }
            finally
            {
                editor.IsReadOnly = false;
                deferral.Complete();
            }
        };
        await dialog.ShowAsync();
        if (savedText is not { } correction)
        {
            return;
        }
        Say("Saved.", InfoBarSeverity.Success);
        var learned = await Task.Run(() => _services.Learning.LearnFromFix(original, correction));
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
            var undone = _services.Learning.Undo(learned);
            if (!undone.Saved)
            {
                Say("Couldn't save all the changes. Try Undo again.", InfoBarSeverity.Error);
                return;
            }
            _shownLearned = null;
            Say(LearnedNotice.Undone(undone), InfoBarSeverity.Informational);
        }
        LearnedBar.IsOpen = false;
    }

    private void OnLearnedBarClosed(InfoBar sender, InfoBarClosedEventArgs args) => _shownLearned = null;

    private void OnCopy(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { HasText: true } row || CurrentRecord(row) is not { DisplayText.Length: > 0 } record)
        {
            return;
        }
        var package = new DataPackage();
        package.SetText(record.DisplayText);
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
        if (RowFor(sender) is not { CanRetry: true } row || sender is not Button button
            || CurrentRecord(row) is not { } record)
        {
            return;
        }
        var selection = _services.CaptureSelection();
        if (!row.Matches(selection) || record != row.Record)
        {
            Say("The dictation or service changed. Check the refreshed row and press Retry again.", InfoBarSeverity.Informational);
            Refresh();
            return;
        }
        button.IsEnabled = false;
        Say("Retrying…", InfoBarSeverity.Informational);
        RetryOutcome outcome;
        try
        {
            outcome = await _services.RetryQueue.RetrySingleAsync(record, selection);
        }
        catch (ObjectDisposedException)
        {
            return; // the app is quitting
        }
        finally
        {
            // The list may have given this button to another row meanwhile.
            button.IsEnabled = RowFor(button)?.CanRetry ?? false;
        }
        var (message, severity) = outcome switch
        {
            RetryOutcome.Recovered => ("Transcribed.", InfoBarSeverity.Success),
            RetryOutcome.RecoveredPartly => ("Transcribed, but some words may still be missing.", InfoBarSeverity.Warning),
            RetryOutcome.QueuedForNetwork or RetryOutcome.WaitingForOriginalService or RetryOutcome.Offline =>
                (HistoryRowPresenter.OfflineNotice(outcome), InfoBarSeverity.Informational),
            RetryOutcome.Blocked => ("The service refused this request. Check your account and Transcription settings.", InfoBarSeverity.Error),
            RetryOutcome.Failed => ("Couldn't transcribe this recording.", InfoBarSeverity.Error),
            RetryOutcome.FailedKeptText => ("Couldn't replace the transcript. Your text is unchanged.", InfoBarSeverity.Error),
            RetryOutcome.KeptCorrection => ("Kept your fix; the retry finished after you edited it.", InfoBarSeverity.Informational),
            RetryOutcome.AudioGone or RetryOutcome.AudioGoneKeptText =>
                ("The recording is no longer kept, so it can't be retried.", InfoBarSeverity.Warning),
            RetryOutcome.Busy or RetryOutcome.InFlight => ("Busy with another retry; try again in a moment.", InfoBarSeverity.Informational),
            RetryOutcome.SaveFailed => ("Could not save the new transcript. The recording is still in History. Try again.", InfoBarSeverity.Error),
            RetryOutcome.TryAgainLater =>
                ("Couldn't read this recording. Try again in a moment.", InfoBarSeverity.Warning),
            RetryOutcome.FromNewerVersion => ("A newer version of the app saved this dictation; retry it there.", InfoBarSeverity.Warning),
            _ => ("", InfoBarSeverity.Informational),
        };
        Say(message, severity);
        Refresh();
    }

    private void OnDelete(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row && CurrentRecord(row) is { } record)
        {
            if (record != row.Record || SessionMetaFile.TryRead(record.Folder) is { } meta && DictationRecord.RecordId(meta.Id) != row.Id)
            {
                Say("This dictation changed. Check the refreshed row before deleting it.", InfoBarSeverity.Warning);
                Refresh();
                return;
            }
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
