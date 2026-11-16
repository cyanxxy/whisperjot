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
using Windows.UI.ViewManagement;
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

    private readonly WhisperJotServices _services;
    private readonly DictationCoordinator _coordinator;
    private readonly PillPresenter _presenter;
    private readonly HeldBackgroundNotice _notices = new();
    private readonly DispatcherQueueTimer _dismissTimer;
    private readonly DispatcherQueueTimer _meterTimer;
    private readonly MeterMotion _meterMotion = new();
    private readonly MeterBar[] _meterBars = new MeterBar[MeterMotion.BarCount];
    private readonly Brush[] _brandBrushes;
    private readonly UISettings _uiSettings = new();
    private readonly nint _handle;
    private readonly double _meterMinHeight;
    private readonly double _meterMaxHeight;
    private long _meterStarted;
    private bool _meterAnimated;
    /// <summary>Null while the meter is hidden; otherwise whether it shows the transcribing chase.</summary>
    private bool? _meterTranscribing;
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
        _meterMinHeight = (double)Application.Current.Resources["JotPillMeterMinHeight"];
        _meterMaxHeight = (double)Application.Current.Resources["JotPillMeterMaxHeight"];
        _brandBrushes = new Brush[4];
        _brandBrushes[(int)BrandColour.Blue] = (Brush)Application.Current.Resources["JotBrandBlueBrush"];
        _brandBrushes[(int)BrandColour.Red] = (Brush)Application.Current.Resources["JotBrandRedBrush"];
        _brandBrushes[(int)BrandColour.Yellow] = (Brush)Application.Current.Resources["JotBrandYellowBrush"];
        _brandBrushes[(int)BrandColour.Green] = (Brush)Application.Current.Resources["JotBrandGreenBrush"];

        _handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.SetBorderAndTitleBar(hasBorder: false, hasTitleBar: false);
            presenter.IsResizable = false;
            presenter.IsMaximizable = false;
            presenter.IsMinimizable = false;
            presenter.IsAlwaysOnTop = true;
            // An overlapped window is otherwise held to the system's minimum
            // tracking size, larger than the resting dot (40 × 8), the success
            // tick or a short notice, which became a box with the content at one end.
            presenter.PreferredMinimumWidth = 1;
            presenter.PreferredMinimumHeight = 1;
        }
        AppWindow.IsShownInSwitchers = false;
        OverlayWindow.Apply(_handle);

        _dismissTimer = DispatcherQueue.CreateTimer();
        _dismissTimer.IsRepeating = false;
        _dismissTimer.Tick += (_, _) => Rest();
        _meterTimer = DispatcherQueue.CreateTimer();
        _meterTimer.Tick += (_, _) => DrawMeter();

        _coordinator.Changed += OnCoordinatorChanged;
        settings.Changed += OnSettingsChanged;
        // Raised off the UI thread, by the retry drain and crash recovery.
        services.RetryQueue.Drained += OnDrained;
        services.RetryQueue.DrainBlocked += OnDrainBlocked;
        services.RetryQueue.TranscriptionSucceeded += OnTranscriptionSucceeded;
        services.Recovery.RecoveredLastDictation += OnRecovered;
        Closed += (_, _) =>
        {
            _meterTimer.Stop();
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
        StopMeter();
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
        if (_meterTranscribing == false && !_meterAnimated)
        {
            DrawMeter(); // animated bars read the level on their own clock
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
        if (listening || content.Kind == PillKind.Processing)
        {
            StartMeter(transcribing: !listening);
        }
        else
        {
            StopMeter();
        }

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

    /// <summary>
    /// Shows the meter: gliding with the voice while listening, chasing under
    /// the brand colours while transcribing, as on macOS. With Windows
    /// animations off it holds still and follows each level as it arrives.
    /// </summary>
    private void StartMeter(bool transcribing)
    {
        if (_meterTranscribing == transcribing)
        {
            return; // Listening → ListeningLocked is the same recording
        }
        if (_meterTranscribing is null)
        {
            _meterMotion.Reset();
            _meterStarted = TimeProvider.System.GetTimestamp();
        }
        _meterTranscribing = transcribing;
        Meter.Visibility = Visibility.Visible;
        // The Settings › Accessibility › Animation effects switch
        // (UISettings.AnimationsEnabled reference, checked 2026-11-16).
        _meterAnimated = _uiSettings.AnimationsEnabled;
        _meterTimer.Stop();
        DrawMeter();
        if (_meterAnimated)
        {
            _meterTimer.Interval = transcribing ? MeterMotion.TranscribingFrame : MeterMotion.ListeningFrame;
            _meterTimer.Start();
        }
    }

    /// <summary>Hides the meter and stops its clock: nothing ticks between dictations.</summary>
    private void StopMeter()
    {
        _meterTimer.Stop();
        _meterTranscribing = null;
        Meter.Visibility = Visibility.Collapsed;
    }

    private void DrawMeter()
    {
        if (_meterTranscribing is not { } transcribing)
        {
            return;
        }
        var level = _coordinator.MicLevel;
        var now = TimeProvider.System.GetElapsedTime(_meterStarted);
        if (!_meterAnimated)
        {
            MeterMotion.Still(level, transcribing, _meterBars);
        }
        else if (transcribing)
        {
            MeterMotion.Transcribe(now, _meterBars);
        }
        else
        {
            _meterMotion.Listen(level, now, _meterBars);
        }

        var bars = Meter.Children;
        for (var i = 0; i < bars.Count && i < _meterBars.Length; i++)
        {
            var bar = (Rectangle)bars[i];
            var frame = _meterBars[i];
            // The floor keeps the bars visible in silence, so the pill reads as "listening".
            bar.Height = _meterMinHeight + ((_meterMaxHeight - _meterMinHeight) * frame.Fraction);
            bar.Opacity = frame.Opacity;
            var fill = _brandBrushes[(int)frame.Colour];
            if (!ReferenceEquals(bar.Fill, fill))
            {
                bar.Fill = fill;
            }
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
        var frame = new RectInt32(area.X + ((area.Width - width) / 2), area.Y + area.Height - height - margin, width, height);
        var crossesScale = Math.Abs(OverlayWindow.ScaleFor(_handle) - scale) > 0.001;
        AppWindow.MoveAndResize(frame);
        if (crossesScale)
        {
            // Landing on a monitor of another scale makes the window rescale
            // itself for the new DPI, on top of the size already computed for
            // it; set the frame again now that the scales agree.
            AppWindow.MoveAndResize(frame);
        }
        if (!_visible)
        {
            OverlayWindow.ShowWithoutActivating(_handle);
            _visible = true;
        }
    }

    private void Hide()
    {
        _dismissTimer.Stop();
        StopMeter();
        if (_visible)
        {
            OverlayWindow.Hide(_handle);
            _visible = false;
        }
    }
}
