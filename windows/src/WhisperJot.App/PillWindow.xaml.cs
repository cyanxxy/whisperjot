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
using WhisperJot.Core.Transcription;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>
/// Draws <see cref="PillPresenter"/>'s output. It follows the coordinator,
/// which raises Changed on this (the UI) thread.
/// </summary>
public sealed partial class PillWindow : Window
{
    private readonly WhisperJotServices _services;
    private readonly DictationCoordinator _coordinator;
    private readonly PillPresenter _presenter;
    private readonly HeldBackgroundNotice _notices = new();
    private readonly DispatcherQueueTimer _dismissTimer;
    private readonly DispatcherQueueTimer _meterTimer;
    private readonly DispatcherQueueTimer _statusTimer;
    private readonly MeterMotion _meterMotion = new();
    private readonly MeterBar[] _meterBars = new MeterBar[MeterMotion.BarCount];
    private readonly Brush[] _brandBrushes;
    private readonly nint _handle;
    private readonly Size _idleDot;
    private readonly double _bottomMargin;
    private readonly double _meterMinHeight;
    private readonly double _meterMaxHeight;
    private long _meterStarted;
    private bool _meterAnimated;
    /// <summary>Null while the meter is hidden; otherwise whether it shows the transcribing chase.</summary>
    private bool? _meterTranscribing;
    private long _processingStarted;
    private DictationState? _shownState;
    private string? _shownHint;
    private bool _visible;
    private bool _resting;
    /// <summary>Collapsing before it hides; nothing is on it any more.</summary>
    private bool _hiding;
    private bool _haloing;
    private bool _sweeping;
    private PillKind _shownKind = PillKind.Hidden;
    /// <summary>The display the pill belongs on, and the one it was last placed on.</summary>
    private ActiveDisplay _display;
    private ActiveDisplay _placedOn;
    /// <summary>The window's size now, where it is springing from, and to.</summary>
    private Size _size;
    private Size _from;
    private Size _to;
    private Spring _spring;
    private long _moveStarted;
    private bool _moving;

    public PillWindow(WhisperJotServices services)
    {
        InitializeComponent();
        _services = services;
        _coordinator = services.Coordinator;
        var settings = services.Settings;
        _presenter = new PillPresenter(
            () => services.ServiceName,
            () => HasServiceKey(services),
            () => settings.Current.HotkeyKey.DisplayName(),
            () => settings.Current.TranscriptionProvider.RunsOnThisPc());
        _meterMinHeight = Token("JotPillMeterMinHeight");
        _meterMaxHeight = Token("JotPillMeterMaxHeight");
        _idleDot = new Size(Token("JotIdleDotWidth"), Token("JotIdleDotHeight"));
        _bottomMargin = Token("JotPillBottomMargin");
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
        // A one-shot tick for the next text change, independent of animations
        // and mic delivery (Microsoft DispatcherQueueTimer, 2026-12-30).
        _statusTimer = DispatcherQueue.CreateTimer();
        _statusTimer.IsRepeating = false;
        _statusTimer.Tick += (_, _) =>
        {
            if (UpdateStatus())
            {
                Place(DesiredSize(Body), Spring.DefaultSpatial);
            }
        };

        _coordinator.Changed += OnCoordinatorChanged;
        settings.Changed += OnSettingsChanged;
        // Raised off the UI thread, by the retry drain and crash recovery.
        services.RetryQueue.Drained += OnDrained;
        services.RetryQueue.DrainBlocked += OnDrainBlocked;
        services.RetryQueue.TranscriptionSucceeded += OnTranscriptionSucceeded;
        services.Recovery.RecoveredLastDictation += OnRecovered;
        services.Coordinator.WordsMissing += OnWordsMissing;
        Closed += (_, _) =>
        {
            _meterTimer.Stop();
            _dismissTimer.Stop();
            _statusTimer.Stop();
            StopMoving();
            _coordinator.Changed -= OnCoordinatorChanged;
            settings.Changed -= OnSettingsChanged;
            services.RetryQueue.Drained -= OnDrained;
            services.RetryQueue.DrainBlocked -= OnDrainBlocked;
            services.RetryQueue.TranscriptionSucceeded -= OnTranscriptionSucceeded;
            services.Recovery.RecoveredLastDictation -= OnRecovered;
            services.Coordinator.WordsMissing -= OnWordsMissing;
        };
        DispatcherQueue.TryEnqueue(() =>
        {
            Rest();
            Motion.Breathe(IdleBar); // "I'm here", once
        });
    }

    private static double Token(string key) => (double)Application.Current.Resources[key];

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

    private void OnRecovered(object? sender, RecoveredDictationEventArgs e) =>
        Announce(BackgroundTopic.Recovered, BackgroundNotices.Recovered(e.IsPartial));

    private void OnWordsMissing(object? sender, WordsMissingEventArgs e) =>
        Announce(BackgroundTopic.Partial, BackgroundNotices.WordsMissing(e.Why));

    private void OnTranscriptionSucceeded(object? sender, EventArgs e) =>
        DispatcherQueue.TryEnqueue(_notices.TranscriptionSucceeded);

    /// <summary>
    /// Shows a background notice now if nothing of the user's own dictation is
    /// on the pill, or holds it for <see cref="Rest"/>.
    /// </summary>
    private void Announce(BackgroundTopic topic, PillContent notice) => DispatcherQueue.TryEnqueue(() =>
    {
        // A dictation's own result ("Copied — press Ctrl+V") keeps the pill until it is dismissed.
        var pillIsFree = _coordinator.State.IsAtRest && (_resting || _hiding || !_visible);
        if (_notices.Offer(topic, notice, pillIsFree) is { } now)
        {
            Render(now);
        }
    });

    private void OnSettingsChanged(object? sender, SettingsChangedEventArgs e) => DispatcherQueue.TryEnqueue(() =>
    {
        if (_resting || _hiding || !_visible)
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
        if (!_coordinator.State.IsAtRest)
        {
            return; // a startup or dismissal callback overtaken by a new recording
        }
        _dismissTimer.Stop();
        if (_notices.TakeHeld() is { } held)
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
        _display = OverlayWindow.ActiveDisplay();
        ShowResting(expanded: false);
    }

    private void ShowResting(bool expanded)
    {
        StopDrawing();
        Body.Visibility = Visibility.Collapsed;
        IdleBar.Visibility = Shown(!expanded);
        IdleButton.Visibility = Shown(expanded);
        if (expanded)
        {
            Motion.Appear(IdleButton);
        }
        Place(expanded ? DesiredSize(IdleButton) : _idleDot, Spring.FastSpatial);
    }

    private static Visibility Shown(bool shown) => shown ? Visibility.Visible : Visibility.Collapsed;

    private static Size DesiredSize(UIElement element)
    {
        element.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        return element.DesiredSize;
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
        var before = _shownKind;
        _resting = false;
        _shownKind = content.Kind;

        var listening = IsListening(content.Kind);
        if (before == PillKind.Hidden || (listening && !IsListening(before)))
        {
            // Where the dictation starts is where it stays (experience.md §1.1):
            // a click on another screen mid-sentence must not take the pill along.
            _display = OverlayWindow.ActiveDisplay();
        }
        var processing = content.Kind == PillKind.Processing;
        var locked = content.Kind == PillKind.ListeningLocked;
        if (processing && before != PillKind.Processing)
        {
            // Finalizing, transcribing and inserting share one deadline.
            _processingStarted = TimeProvider.System.GetTimestamp();
        }
        IdleBar.Visibility = Visibility.Collapsed;
        IdleButton.Visibility = Visibility.Collapsed;
        Body.Visibility = Visibility.Visible;
        Body.Padding = (Thickness)Application.Current.Resources[locked ? "JotPillLockedPadding" : "JotPillPadding"];
        RecordingDot.Visibility = Shown(listening);
        SuccessIcon.Visibility = Shown(content.Kind == PillKind.Success);
        NoticeIcon.Visibility = Shown(content.Kind == PillKind.Notice);
        ErrorIcon.Visibility = Shown(content.Kind == PillKind.Error);
        StopMark.Visibility = Shown(locked);
        Message.Text = content.Text ?? "";
        Message.Visibility = Shown(processing || !string.IsNullOrEmpty(content.Text));
        if (listening || processing)
        {
            StartMeter(transcribing: processing);
        }
        else
        {
            StopMeter();
        }
        UpdateStatus();
        DrawHalo(listening);

        var size = DesiredSize(Body);
        Place(size, SpringFor(content.Kind, appearing: before == PillKind.Hidden));
        DrawSweep(processing, size.Width);
        Arrive(before, content.Kind);
        if (content.DismissAfter is TimeSpan after)
        {
            _dismissTimer.Interval = after;
            _dismissTimer.Start();
        }
    }

    private static bool IsListening(PillKind kind) => kind is PillKind.Listening or PillKind.ListeningLocked;

    /// <summary>The design contract's springs (experience.md §1.6): expressive for the moments worth noticing, ordinary for the rest.</summary>
    private static Spring SpringFor(PillKind kind, bool appearing) => kind switch
    {
        PillKind.ListeningLocked or PillKind.Success => Spring.ExpressiveFastSpatial,
        _ when appearing => Spring.ExpressiveDefaultSpatial,
        _ => Spring.DefaultSpatial,
    };

    /// <summary>What a change of state does to the content: a landing check, a shake for an error, a settle for the rest.</summary>
    private void Arrive(PillKind before, PillKind now)
    {
        if (before == now)
        {
            return; // new words in the same state
        }
        if (IsListening(before) && now == PillKind.ListeningLocked)
        {
            Motion.Pop(StopMark); // the same recording: only what is new moves
            return;
        }
        Motion.Appear(Body);
        if (now == PillKind.Success)
        {
            Motion.Pop(SuccessIcon);
        }
        else if (now == PillKind.Error)
        {
            Motion.Shake(Body);
        }
    }

    private void DrawHalo(bool listening)
    {
        if (listening == _haloing)
        {
            return;
        }
        _haloing = listening;
        if (listening)
        {
            Motion.Halo(RecordingHalo);
        }
        else
        {
            Motion.StopHalo(RecordingHalo);
        }
    }

    private void DrawSweep(bool processing, double width)
    {
        if (processing == _sweeping)
        {
            return; // finalizing, transcribing and inserting are one wait, and one sweep
        }
        _sweeping = processing;
        SweepLine.Visibility = Shown(processing);
        if (processing)
        {
            Motion.Sweep(SweepLine, width);
        }
        else
        {
            Motion.StopSweep(SweepLine);
        }
    }

    /// <summary>
    /// Recompute from the current session on every tick, even one queued
    /// before Stop. Only a change of layout needs another measurement.
    /// </summary>
    private bool UpdateStatus()
    {
        _statusTimer.Stop();
        var wasVisible = TimerText.Visibility;
        if (IsListening(_shownKind))
        {
            var elapsed = TimeProvider.System.GetElapsedTime(_meterStarted);
            var shown = _shownKind == PillKind.ListeningLocked || elapsed >= PillPresenter.TimerAppearsAfter;
            TimerText.Visibility = Shown(shown);
            if (shown)
            {
                TimerText.Text = PillPresenter.Timer(elapsed);
            }
            _statusTimer.Interval = shown ? PillPresenter.UntilTimerChanges(elapsed) : PillPresenter.TimerAppearsAfter - elapsed;
            _statusTimer.Start();
            return wasVisible != TimerText.Visibility;
        }
        TimerText.Visibility = Visibility.Collapsed;
        if (_shownKind == PillKind.Processing)
        {
            var remaining = TimeoutPolicy.SlowStateUI - TimeProvider.System.GetElapsedTime(_processingStarted);
            if (remaining > TimeSpan.Zero)
            {
                _statusTimer.Interval = remaining;
                _statusTimer.Start();
            }
            var text = PillPresenter.Processing(remaining <= TimeSpan.Zero);
            if (Message.Text != text)
            {
                Message.Text = text;
                return true;
            }
        }
        return wasVisible != TimerText.Visibility;
    }

    /// <summary>Stops everything that draws on its own: nothing ticks between dictations.</summary>
    private void StopDrawing()
    {
        StopMeter();
        _statusTimer.Stop();
        DrawHalo(listening: false);
        DrawSweep(processing: false, width: 0);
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
        if (!transcribing || _meterTranscribing is null)
        {
            _meterMotion.Reset();
            _meterStarted = TimeProvider.System.GetTimestamp();
        }
        _meterTranscribing = transcribing;
        Meter.Visibility = Visibility.Visible;
        _meterAnimated = Motion.Enabled;
        _meterTimer.Stop();
        DrawMeter();
        if (_meterAnimated)
        {
            _meterTimer.Interval = transcribing ? MeterMotion.TranscribingFrame : MeterMotion.ListeningFrame;
            _meterTimer.Start();
        }
    }

    /// <summary>Hides the meter and stops its clock.</summary>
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

    /// <summary>
    /// Takes the window to <paramref name="size"/>, centred at the bottom of its
    /// display: on a spring, growing out of the resting bar's size if it was
    /// hidden. On another display than before, or with Windows animations off,
    /// it is simply there.
    /// </summary>
    private void Place(Size size, Spring spring)
    {
        _hiding = false;
        var travels = _visible && _display != _placedOn;
        _placedOn = _display;
        if (!_visible)
        {
            _size = _idleDot;
        }
        if (!Motion.Enabled || travels)
        {
            StopMoving();
            _to = size;
            SetFrame(size);
        }
        else if (!_moving && _size == size)
        {
            SetFrame(size); // already that size; perhaps not yet in its place
        }
        else if (!_moving || _to != size)
        {
            SetFrame(_size);
            _from = _size;
            _to = size;
            _spring = spring;
            _moveStarted = TimeProvider.System.GetTimestamp();
            StartMoving();
        }
        if (!_visible)
        {
            OverlayWindow.ShowWithoutActivating(_handle);
            _visible = true;
        }
    }

    private void StartMoving()
    {
        if (!_moving)
        {
            _moving = true;
            CompositionTarget.Rendering += OnFrame;
        }
    }

    private void StopMoving()
    {
        if (_moving)
        {
            _moving = false;
            CompositionTarget.Rendering -= OnFrame;
        }
    }

    /// <summary>One step of the spring, with the screen's own refresh.</summary>
    private void OnFrame(object? sender, object e)
    {
        var elapsed = TimeProvider.System.GetElapsedTime(_moveStarted);
        if (!_spring.IsSettled(elapsed))
        {
            var progress = _spring.Progress(elapsed);
            SetFrame(new Size(
                Math.Max(1, _from.Width + ((_to.Width - _from.Width) * progress)),
                Math.Max(1, _from.Height + ((_to.Height - _from.Height) * progress))));
            return;
        }
        StopMoving();
        SetFrame(_to);
        if (_hiding)
        {
            HideNow();
        }
    }

    private void SetFrame(Size size)
    {
        _size = size;
        // The target monitor's scale: the window may still sit on another one.
        var scale = _display.Scale;
        var width = (int)Math.Ceiling(size.Width * scale);
        var height = (int)Math.Ceiling(size.Height * scale);
        var margin = (int)(_bottomMargin * scale);
        var frame = new RectInt32(
            _display.X + ((_display.Width - width) / 2), _display.Y + _display.Height - height - margin, width, height);
        var crossesScale = Math.Abs(OverlayWindow.ScaleFor(_handle) - scale) > 0.001;
        AppWindow.MoveAndResize(frame);
        if (crossesScale)
        {
            // Landing on a monitor of another scale makes the window rescale
            // itself for the new DPI, on top of the size already computed for
            // it; set the frame again now that the scales agree.
            AppWindow.MoveAndResize(frame);
        }
    }

    /// <summary>Collapses to the resting bar's size, then goes.</summary>
    private void Hide()
    {
        _dismissTimer.Stop();
        StopDrawing();
        Body.Visibility = Visibility.Collapsed;
        IdleButton.Visibility = Visibility.Collapsed;
        IdleBar.Visibility = Visibility.Collapsed;
        if (!_visible)
        {
            return;
        }
        Place(_idleDot, Spring.FastSpatial);
        if (_moving)
        {
            _hiding = true;
        }
        else
        {
            HideNow();
        }
    }

    private void HideNow()
    {
        _hiding = false;
        _visible = false;
        OverlayWindow.Hide(_handle);
    }
}
