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

using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Learning;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>One History row as the list shows it.</summary>
public sealed partial class HistoryRow
{
    /// <summary>Builds the row; reads the disk (does the audio still exist), so call it off the UI thread.</summary>
    internal HistoryRow(DictationRecord record, DateTimeOffset now)
    {
        Record = record;
        Id = record.Id;
        Text = record.DisplayText.Length > 0 ? record.DisplayText : "(no transcript yet)";
        HasText = record.DisplayText.Length > 0;
        var when = record.StartedAt.ToLocalTime().ToString("g", CultureInfo.CurrentCulture);
        Heading = record.TargetAppName is { Length: > 0 } app ? $"{when} · {app}" : when;
        var view = HistoryRowPresenter.For(record, File.Exists(WhisperJot.Core.Storage.FileLayout.AudioPcm(record.Folder)), now);
        Status = view.Status;
        StatusVisibility = Status.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        Detail = view.Detail;
        DetailVisibility = Detail.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        CanRetry = view.CanRetry;
    }

    internal DictationRecord Record { get; }

    public string Id { get; }

    public string Heading { get; }

    public string Text { get; }

    public bool HasText { get; }

    public string Status { get; }

    public Visibility StatusVisibility { get; }

    public string Detail { get; }

    public Visibility DetailVisibility { get; }

    public bool CanRetry { get; }
}

/// <summary>Past dictations, searchable, with Fix, Copy, Retry and Delete.</summary>
public sealed partial class HistoryWindow : Window
{
    private readonly WhisperJotServices _services;
    private readonly DispatcherQueueTimer _searchDebounce;
    private List<HistoryRow> _rows = [];
    private int _refreshGeneration;
    /// <summary>The search the rows on screen answer.</summary>
    private string _shownQuery = "";
    /// <summary>What the open "Learned" bar would undo.</summary>
    private LearnedWords? _shownLearned;

    public HistoryWindow(WhisperJotServices services)
    {
        InitializeComponent();
        _services = services;
        var scale = OverlayWindow.ScaleFor(WinRT.Interop.WindowNative.GetWindowHandle(this));
        AppWindow.Resize(new SizeInt32(
            (int)((double)Application.Current.Resources["JotHistoryWidth"] * scale),
            (int)((double)Application.Current.Resources["JotHistoryHeight"] * scale)));
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"));
        Title = $"{services.Identity.DisplayName} History";
        _searchDebounce = DispatcherQueue.CreateTimer();
        _searchDebounce.Interval = TimeSpan.FromMilliseconds((double)Application.Current.Resources["JotSearchDebounceMilliseconds"]);
        _searchDebounce.IsRepeating = false;
        _searchDebounce.Tick += (_, _) => Refresh();
        _services.History.Changed += OnHistoryChanged;
        _services.Settings.Changed += OnSettingsChanged;
        Closed += (_, _) =>
        {
            _searchDebounce.Stop();
            _services.History.Changed -= OnHistoryChanged;
            _services.Settings.Changed -= OnSettingsChanged;
        };
        Refresh();
    }

    private void OnHistoryChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    /// <summary>The empty list names the dictation key, which Settings can change while this is open.</summary>
    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(() =>
    {
        EmptyLine.Text = EmptyText(_shownQuery);
    });

    private string EmptyText(string query) =>
        HistoryRowPresenter.Empty(query, _services.Settings.Current.HotkeyKey.DisplayName());

    private void OnSearchChanged(object sender, TextChangedEventArgs e)
    {
        // What the last action did is no longer what the user is looking at.
        StatusLine.Text = "";
        _searchDebounce.Stop();
        _searchDebounce.Start();
    }

    /// <summary>
    /// Queries History off the UI thread and swaps the whole list in. A newer
    /// refresh (a keystroke, a new dictation) supersedes one still running.
    /// </summary>
    private async void Refresh()
    {
        var generation = ++_refreshGeneration;
        var query = SearchBox.Text.Trim();
        var rows = await Task.Run(() =>
        {
            var now = DateTimeOffset.UtcNow;
            return _services.History.Records(query.Length == 0 ? null : query).Select(record => new HistoryRow(record, now)).ToList();
        });
        if (generation != _refreshGeneration)
        {
            return;
        }
        _rows = rows;
        _shownQuery = query;
        Rows.ItemsSource = _rows;
        // Its own line: every action ends in a refresh, which must not blank
        // what the action just said on the status line.
        EmptyLine.Text = EmptyText(query);
        EmptyLine.Visibility = _rows.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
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
            XamlRoot = Content.XamlRoot,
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
            var confirm = new ContentDialog
            {
                XamlRoot = Content.XamlRoot,
                Title = "This text changed while you were editing",
                Content = "A retry finished and replaced it. Save your version over the new text?",
                PrimaryButtonText = "Save mine",
                CloseButtonText = "Keep the new text",
                DefaultButton = ContentDialogButton.Close,
            };
            if (await confirm.ShowAsync() != ContentDialogResult.Primary)
            {
                StatusLine.Text = "Kept the new text; your edit wasn't saved.";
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
            StatusLine.Text = "Couldn't save that fix; the original text is unchanged.";
            return;
        }
        StatusLine.Text = "Saved.";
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
            _services.Learning.Undo(learned);
            StatusLine.Text = $"{LearnedNotice.Undone(learned)}; it won't be learned again.";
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
        Clipboard.SetContent(package);
        StatusLine.Text = "Copied.";
    }

    private async void OnRetry(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is not { } row || sender is not Button button)
        {
            return;
        }
        button.IsEnabled = false;
        StatusLine.Text = "Retrying…";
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
            button.IsEnabled = true;
        }
        StatusLine.Text = outcome switch
        {
            RetryOutcome.Recovered => "Transcribed.",
            RetryOutcome.QueuedForNetwork or RetryOutcome.Offline => "You're offline; it will retry when you're back online.",
            RetryOutcome.Blocked => "Your service refused it; check your key in Settings.",
            RetryOutcome.Failed or RetryOutcome.FailedKeptText => "That didn't work; the details are on the row.",
            RetryOutcome.KeptCorrection => "Kept your fix; the retry finished after you edited it.",
            RetryOutcome.AudioGone or RetryOutcome.AudioGoneKeptText => "The recording is no longer kept, so it can't be retried.",
            RetryOutcome.Busy or RetryOutcome.InFlight => "Busy with another retry; try again in a moment.",
            RetryOutcome.TryAgainLater => "Another program has this dictation open; the recording is safe, try again in a moment.",
            RetryOutcome.FromNewerVersion => "A newer version of the app saved this dictation; retry it there.",
            _ => "",
        };
        Refresh();
    }

    private void OnDelete(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            StatusLine.Text = _services.History.Delete(row.Id, removeFolder: true) switch
            {
                HistoryDeletion.InUse => "Another program has this recording open, so it wasn't deleted. Try again in a moment.",
                HistoryDeletion.RowLeft => "The recording is deleted; its row goes away the next time the app starts.",
                _ => "",
            };
            Refresh();
        }
    }
}
