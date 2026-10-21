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
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>One History row as the list shows it.</summary>
public sealed partial class HistoryRow
{
    internal HistoryRow(DictationRecord record)
    {
        Record = record;
        Id = record.Id;
        Text = record.DisplayText.Length > 0 ? record.DisplayText : "(no transcript yet)";
        HasText = record.DisplayText.Length > 0;
        var when = record.StartedAt.ToLocalTime().ToString("g", CultureInfo.CurrentCulture);
        Heading = record.TargetAppName is { Length: > 0 } app ? $"{when} · {app}" : when;
        Status = record.Status switch
        {
            SessionStatus.Failed => $"Failed ({record.ErrorCode ?? "unknown"}){(record.ErrorMessage is { } m ? $": {m}" : "")}",
            SessionStatus.QueuedForRetry => "Waiting to retry",
            SessionStatus.Cancelled => "Cancelled — kept so you can retry",
            SessionStatus.Recorded or SessionStatus.Recording or SessionStatus.Transcribing => "Not transcribed yet",
            _ => "",
        };
        StatusVisibility = Status.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        CanRetry = record.Status is SessionStatus.Failed or SessionStatus.QueuedForRetry or SessionStatus.Cancelled
            or SessionStatus.Recorded;
    }

    internal DictationRecord Record { get; }

    public string Id { get; }

    public string Heading { get; }

    public string Text { get; }

    public bool HasText { get; }

    public string Status { get; }

    public Visibility StatusVisibility { get; }

    public bool CanRetry { get; }
}

/// <summary>Past dictations, searchable, with Copy, Retry and Delete.</summary>
public sealed partial class HistoryWindow : Window
{
    private readonly WhisperJotServices _services;
    private readonly DispatcherQueueTimer _searchDebounce;
    private List<HistoryRow> _rows = [];
    private int _refreshGeneration;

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
        Closed += (_, _) =>
        {
            _searchDebounce.Stop();
            _services.History.Changed -= OnHistoryChanged;
        };
        Refresh();
    }

    private void OnHistoryChanged(object? sender, EventArgs e) => DispatcherQueue.TryEnqueue(Refresh);

    private void OnSearchChanged(object sender, TextChangedEventArgs e)
    {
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
        var records = await Task.Run(() => _services.History.Records(query.Length == 0 ? null : query));
        if (generation != _refreshGeneration)
        {
            return;
        }
        _rows = records.Select(record => new HistoryRow(record)).ToList();
        Rows.ItemsSource = _rows;
        StatusLine.Text = _rows.Count == 0 ? "Nothing here yet. Hold your dictation key and speak." : "";
    }

    private HistoryRow? RowFor(object sender) =>
        (sender as FrameworkElement)?.Tag is string id ? _rows.FirstOrDefault(row => row.Id == id) : null;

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
            RetryOutcome.AudioGone or RetryOutcome.AudioGoneKeptText => "The recording is no longer kept, so it can't be retried.",
            RetryOutcome.Busy or RetryOutcome.InFlight => "Busy with another retry; try again in a moment.",
            _ => "",
        };
        Refresh();
    }

    private void OnDelete(object sender, RoutedEventArgs e)
    {
        if (RowFor(sender) is { } row)
        {
            _services.History.Delete(row.Id, removeFolder: true);
            Refresh();
        }
    }
}
