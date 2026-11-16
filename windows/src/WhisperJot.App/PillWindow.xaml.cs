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

using System.ComponentModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using Windows.Graphics;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>
/// Draws <see cref="PillPresenter"/>'s output. It follows the coordinator,
/// which raises Changed on this (the UI) thread.
/// </summary>
public sealed partial class PillWindow : Window
{
    // Segoe Fluent Icons code points.
    private const string CheckGlyph = "";
    private const string InfoGlyph = "";
    private const string ErrorGlyph = "";
    private const string MicrophoneGlyph = "\uE720";

    /// <summary>Relative bar heights, so the meter reads as a voice, not a block.</summary>
    private static readonly double[] BarShape = [0.55, 0.85, 1.0, 0.75, 0.5];

    private readonly WhisperJotServices _services;
    private readonly DictationCoordinator _coordinator;
    private readonly PillPresenter _presenter;
    private readonly HeldBackgroundNotice _notices = new();
    private readonly DispatcherQueueTimer _dismissTimer;
    private readonly nint _handle;
    private readonly double _meterMaxHeight;
    private DictationState? _shownState;
    private string? _shownHint;
    private bool _visible;
    private bool _resting;
    private PillKind _shownKind = PillKind.Hidden;

    public PillWindow(WhisperJotServices services)
    {
        InitializeComponent();
        _services = services;
        _coordinator = services.Coordinator;
        var settings = services.Settings;
        _presenter = new PillPresenter(
            () => settings.Current.TranscriptionProvider.DisplayName(),
            () => HasServiceKey(services),
            () => settings.Current.HotkeyKey.DisplayName(),
            () => settings.Current.TranscriptionProvider.RunsOnThisPc());
        _meterMaxHeight = (double)Application.Current.Resources["JotPillMeterMaxHeight"];

        _handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.SetBorderAndTitleBar(hasBorder: false, hasTitleBar: false);
            presenter.IsResizable = false;
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = false;
            presenter.IsAlwaysOnTop = true;
        }
        AppWindow.IsShownInSwitchers = false;
        OverlayWindow.Apply(_handle);

        _dismissTimer = DispatcherQueue.CreateTimer();
        _dismissTimer.IsRepeating = false;
        _dismissTimer.Tick += (_, _) => Rest();

        _coordinator.Changed += OnCoordinatorChanged;
        settings.Changed += OnSettingsChanged;
        // Raised off the UI thread, by the retry drain and crash recovery.
        services.RetryQueue.Drained += OnDrained;
        services.RetryQueue.DrainBlocked += OnDrainBlocked;
        services.RetryQueue.TranscriptionSucceeded += OnTranscriptionSucceeded;
        services.Recovery.RecoveredLastDictation += OnRecovered;
        Closed += (_, _) =>
        {
            _coordinator.Changed -= OnCoordinatorChanged;
            settings.Changed -= OnSettingsChanged;
            services.RetryQueue.Drained -= OnDrained;
            services.RetryQueue.DrainBlocked -= OnDrainBlocked;
            services.RetryQueue.TranscriptionSucceeded -= OnTranscriptionSucceeded;
            services.Recovery.RecoveredLastDictation -= OnRecovered;
        };
        DispatcherQueue.TryEnqueue(Rest);
    }

    /// <summary>
    /// Asked while presenting a failure. A Credential Manager read that fails
    /// counts as "has a key": the pill must still show the failure, and must
    /// not tell the user to add a key they already added.
    /// </summary>
    private static bool HasServiceKey(WhisperJotServices services)
    {
        try
        {
            return services.Settings.Current.TranscriptionProvider.SecretAccount() is { } account && services.Secrets.Has(account);
        }
        catch (Win32Exception)
        {
            return true;
        }
    }

    private void OnDrained(object? sender, RetryDrainedEventArgs e) =>
        Announce(BackgroundTopic.Drained, BackgroundNotices.Drained(e.Recovered));

    private void OnDrainBlocked(object? sender, RetryBlockedEventArgs e) =>
        Announce(BackgroundTopic.Blocked, BackgroundNotices.Blocked(e.Error.Kind));

    private void OnRecovered(object? sender, EventArgs e) =>
        Announce(BackgroundTopic.Recovered, BackgroundNotices.Recovered);

    private void OnTranscriptionSucceeded(object? sender, EventArgs e) =>
        DispatcherQueue.TryEnqueue(_notices.TranscriptionSucceeded);

    /// <summary>
    /// Shows a background notice now if nothing of the user's own dictation is
    /// on the pill, or holds it for <see cref="Rest"/>.
    /// </summary>
    private void Announce(BackgroundTopic topic, PillContent notice) => DispatcherQueue.TryEnqueue(() =>
    {
        // A dictation's own result ("Copied — press Ctrl+V") keeps the pill until it is dismissed.
        var pillIsFree = _coordinator.State.IsAtRest && (_resting || !_visible);
        if (_notices.Offer(topic, notice, pillIsFree) is { } now)
        {
            Render(now);
        }
    });

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(() =>
    {
        if (_resting || !_visible)
        {
            Rest(); // the resting indicator was just turned on or off
        }
    });

    /// <summary>
    /// Between dictations: the resting indicator when the user wants it (as on
    /// macOS), otherwise nothing.
    /// </summary>
    private void Rest()
    {
        _dismissTimer.Stop();
        if (_coordinator.State.IsAtRest && _notices.TakeHeld() is { } held)
        {
            Render(held);
            return;
        }
        _shownKind = PillKind.Hidden;
        if (!_services.Settings.Current.ShowIdleIndicator)
        {
            _resting = false;
            Hide();
            return;
        }
        _resting = true;
        ShowResting(expanded: false);
    }

    private void ShowResting(bool expanded)
    {
        var resources = Application.Current.Resources;
        RecordingDot.Visibility = Visibility.Collapsed;
        Meter.Visibility = Visibility.Collapsed;
        Working.IsActive = false;
        Working.Visibility = Visibility.Collapsed;
        Glyph.Glyph = MicrophoneGlyph;
        Glyph.FontSize = (double)resources["JotIdleGlyphSize"];
        Glyph.Foreground = (Brush)resources["JotBrandBlueBrush"];
        Glyph.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;
        Message.Text = "Dictate";
        Message.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;
        Root.Padding = expanded ? (Thickness)resources["JotPillPadding"] : default;
        Root.Width = (double)resources[expanded ? "JotIdleExpandedWidth" : "JotIdleDotWidth"];
        Root.Height = (double)resources[expanded ? "JotIdleExpandedHeight" : "JotIdleDotHeight"];
        Show();
    }

    private void OnPointerEntered(object sender, PointerRoutedEventArgs e)
    {
        if (_resting)
        {
            ShowResting(expanded: true);
        }
    }

    private void OnPointerExited(object sender, PointerRoutedEventArgs e)
    {
        if (_resting)
        {
            ShowResting(expanded: false);
        }
    }

    /// <summary>The resting indicator starts hands-free; the locked pill stops it (macOS's stop button).</summary>
    private void OnTapped(object sender, TappedRoutedEventArgs e)
    {
        if (_resting)
        {
            _services.StartHandsFree();
        }
        else if (_shownKind == PillKind.ListeningLocked)
        {
            _services.StopDictation();
        }
    }

    private void OnCoordinatorChanged(object? sender, EventArgs e)
    {
        var state = _coordinator.State;
        var hint = _coordinator.CoachingHint;
        // Changed also fires for every meter level; the presenter counts
        // sessions, so it only sees real state changes.
        if (!Equals(state, _shownState) || hint != _shownHint)
        {
            _shownState = state;
            _shownHint = hint;
            Render(_presenter.Present(state, hint, _coordinator.LastSilenceReason));
        }
        if (Meter.Visibility == Visibility.Visible)
        {
            SetLevel(_coordinator.MicLevel);
        }
    }

    private void Render(PillContent content)
    {
        _dismissTimer.Stop();
        if (content.Kind == PillKind.Hidden)
        {
            Rest();
            return;
        }
        _resting = false;
        _shownKind = content.Kind;
        var resources = Application.Current.Resources;
        Root.Width = double.NaN;
        Root.Height = (double)resources["JotPillHeight"];
        Root.Padding = (Thickness)resources["JotPillPadding"];
        Glyph.FontSize = (double)resources["JotPillGlyphSize"];

        var listening = content.Kind is PillKind.Listening or PillKind.ListeningLocked;
        RecordingDot.Visibility = listening ? Visibility.Visible : Visibility.Collapsed;
        Meter.Visibility = listening ? Visibility.Visible : Visibility.Collapsed;
        Working.IsActive = content.Kind == PillKind.Processing;
        Working.Visibility = content.Kind == PillKind.Processing ? Visibility.Visible : Visibility.Collapsed;

        (string? glyph, string brush) = content.Kind switch
        {
            PillKind.Success => (CheckGlyph, "JotSuccessBrush"),
            PillKind.Notice => (InfoGlyph, "JotPrimaryBrush"),
            PillKind.Error => (ErrorGlyph, "JotErrorBrush"),
            _ => ((string?)null, "JotOnSurfaceBrush"),
        };
        Glyph.Visibility = glyph is null ? Visibility.Collapsed : Visibility.Visible;
        Glyph.Glyph = glyph ?? "";
        Glyph.Foreground = (Brush)Application.Current.Resources[brush];

        var text = content.Kind == PillKind.Processing ? "Transcribing…" : content.Text;
        Message.Text = text ?? "";
        Message.Visibility = string.IsNullOrEmpty(text) ? Visibility.Collapsed : Visibility.Visible;

        Show();
        if (content.DismissAfter is TimeSpan after)
        {
            _dismissTimer.Interval = after;
            _dismissTimer.Start();
        }
    }

    private void SetLevel(float level)
    {
        var bars = Meter.Children;
        for (var i = 0; i < bars.Count && i < BarShape.Length; i++)
        {
            // A floor keeps the bars visible in silence, so the pill reads as "listening".
            ((Rectangle)bars[i]).Height = Math.Max(4, _meterMaxHeight * BarShape[i] * Math.Clamp(level, 0f, 1f));
        }
    }

    private void Show()
    {
        Root.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        // Sized with the target monitor's scale: the pill may still sit on another one.
        var area = OverlayWindow.ActiveDisplay();
        var scale = area.Scale;
        var width = (int)Math.Ceiling(Root.DesiredSize.Width * scale);
        var height = (int)Math.Ceiling(Root.DesiredSize.Height * scale);
        var margin = (int)((double)Application.Current.Resources["JotPillBottomMargin"] * scale);
        AppWindow.MoveAndResize(new RectInt32(
            area.X + ((area.Width - width) / 2),
            area.Y + area.Height - height - margin,
            width,
            height));
        if (!_visible)
        {
            OverlayWindow.ShowWithoutActivating(_handle);
            _visible = true;
        }
    }

    private void Hide()
    {
        _dismissTimer.Stop();
        if (_visible)
        {
            OverlayWindow.Hide(_handle);
            _visible = false;
        }
    }
}
