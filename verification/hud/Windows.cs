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

using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Presentation;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Core.Transcription;

public sealed class DisplayTests
{
    // Microsoft DispatcherQueueTimer reference, reviewed 2026-12-30.
    // The test chooses each tick explicitly. Stopped timers stay stopped.
    // IsRepeating defaults to true; a one-shot ticks once after Interval;
    // a new Interval restarts a running timer. FireIfDue delivers a tick
    // only once Interval has passed on the scripted clock since Start.
    private sealed class DispatcherQueueTimer(TimeProvider clock)
    {
        private TimeSpan _interval;
        private DateTimeOffset _due;
        public event EventHandler? Tick;
        public bool IsRepeating { get; set; } = true;
        public TimeSpan Interval
        {
            get => _interval;
            set { _interval = value; if (Running) { Start(); } }
        }
        internal bool Running { get; private set; }
        public void Start() { Running = true; _due = clock.GetUtcNow() + _interval; }
        public void Stop() => Running = false;
        public void Fire()
        {
            if (!Running) { return; }
            if (!IsRepeating) { Stop(); }
            else { _due = clock.GetUtcNow() + _interval; }
            Tick?.Invoke(this, EventArgs.Empty);
        }
        public void FireIfDue()
        {
            if (Running && clock.GetUtcNow() >= _due) { Fire(); }
        }
    }

    private sealed class Dispatcher(TimeProvider clock)
    {
        private readonly Queue<Action> _actions = [];
        internal DispatcherQueueTimer CreateTimer() => new(clock);
        internal void TryEnqueue(Action callback) => _actions.Enqueue(callback);
        internal void Drain() { while (_actions.TryDequeue(out var a)) { a(); } }
    }

    private enum Visibility { Visible, Collapsed }
    private sealed class PointerRoutedEventArgs {}
    private sealed class TappedRoutedEventArgs {}
    private sealed class Brush {}
    private readonly record struct Size(double Width, double Height);
    private readonly record struct ActiveDisplay(int X, int Y, int Width, int Height, double Scale);
    private readonly record struct RectInt32(int X, int Y, int Width, int Height);
    private sealed class Thickness {}
    private sealed class Rectangle
    {
        public double Height, Opacity;
        public Brush? Fill;
    }
    private sealed class UIElement
    {
        internal Visibility Visibility;
        internal Thickness Padding = new();
        internal string Text = "";
        internal Size DesiredSize = new(270, 48);
        internal List<Rectangle> Children { get; } = [];
        internal void Measure(Size proposal) {}
    }
    private static class Application
    {
        public static ResourcesHolder Current { get; } = new();
        public sealed class ResourcesHolder
        {
            public Dictionary<string, Thickness> Resources { get; } = new()
            {
                ["JotPillLockedPadding"] = new(), ["JotPillPadding"] = new(),
            };
        }
    }
    private sealed class Compositor
    {
        public event EventHandler<object>? Rendering;
        public void Frame() => Rendering?.Invoke(this, EventArgs.Empty);
        public bool Enabled;
        public void Appear(UIElement element) {}
        public void Breathe(UIElement element) {}
        public void Halo(UIElement element) {}
        public void StopHalo(UIElement element) {}
        public void Pop(UIElement element) {}
        public void Shake(UIElement element) {}
        public void Sweep(UIElement element, double width) {}
        public void StopSweep(UIElement element) {}
    }
    private sealed class WindowSpy
    {
        public ActiveDisplay Screen = new(0, 0, 1920, 1080, 1);
        public ActiveDisplay ActiveDisplay() => Screen;
        public double ScaleFor(nint handle) => 1;
        public void Hide(nint handle) {}
        public void ShowWithoutActivating(nint handle) {}
        public RectInt32 Frame;
        public void MoveAndResize(RectInt32 frame) => Frame = frame;
    }

    private sealed class Services(DictationCoordinator owner)
    {
        private DictationCoordinator Coordinator => owner;
        public Services Settings => this;
        public Services Current => this;
        public bool ShowIdleIndicator;
        /* actions */
    }

    private sealed class Window
    {
        private readonly Services _services;
        private readonly DictationCoordinator _coordinator;
        private readonly PillPresenter _presenter = new(() => "local", () => true, () => "Ctrl");
        private readonly FakeTimeProvider _clock;
        private readonly Dispatcher DispatcherQueue;
        private readonly Compositor Motion = new();
        private Compositor CompositionTarget => Motion;
        private readonly WindowSpy OverlayWindow = new();
        private WindowSpy AppWindow => OverlayWindow;
        /* controls */
        /* fields */
        internal Window(CoordinatorHarness h, bool animations, bool idle)
        {
            _clock = h.Time;
            DispatcherQueue = new(h.Time);
            _coordinator = h.Coordinator;
            _services = new Services(h.Coordinator) { ShowIdleIndicator = idle };
            Motion.Enabled = animations;
            _handle = 1;
            _meterMinHeight = 6;
            _meterMaxHeight = 38;
            _bottomMargin = 16;
            _idleDot = new Size(40, 8);
            _brandBrushes = [new(), new(), new(), new()];
            for (int i = 0; i < 5; i++) { Meter.Children.Add(new Rectangle()); }
            /* timers */

        internal void Tap() => OnTapped(this, new TappedRoutedEventArgs());
        internal void Flush() => DispatcherQueue.Drain();
        internal void Tick()
        {
            _meterTimer.Fire();
            _statusTimer.FireIfDue();
            CompositionTarget.Frame();
        }
        internal void Dismiss() => _dismissTimer.Fire();
        internal void LateStatusTick() => UpdateStatus();
        internal void LateDismissal() => Rest();
        internal void SetIdle(bool show)
        {
            _services.ShowIdleIndicator = show;
            OnSettingsChanged(null, null!);
            Flush();
        }
        internal void Select(ActiveDisplay screen) => OverlayWindow.Screen = screen;
        internal RectInt32 Bounds => AppWindow.Frame;
        internal bool Visible => _visible;
        internal bool Moving => _moving;
        internal bool MeterRunning => _meterTimer.Running;
        internal bool Dismissing => _dismissTimer.Running;
        internal bool StopShown => StopMark.Visibility == Visibility.Visible && Body.Visibility == Visibility.Visible;
        internal PillKind Kind => _shownKind;
        internal string Timer => TimerText.Visibility == Visibility.Visible && Body.Visibility == Visibility.Visible ? TimerText.Text : "";
        internal string Status => Message.Visibility == Visibility.Visible && Body.Visibility == Visibility.Visible ? Message.Text : "";
        internal bool BarsInRange => Meter.Children.All(b => b.Height >= 6 && b.Height <= 38 && b.Opacity >= 0 && b.Opacity <= 1);
        /* handlers */

    private static void Start(CoordinatorHarness h, Window p, bool locked)
    {
        p.Flush();
        if (locked) { h.Dispatcher.Run(p.Tap); }
        else { Assert.True(h.Handle(HotkeyIntent.Begin)); }
        h.Pump();
        Assert.Equal(new DictationState.Recording(locked), h.State);
        h.Level(0.1f);
        h.Pump();
        Assert.Equal(locked, p.StopShown);
    }

    [Fact]
    public void Tap_intents_and_cancelled_dismissals_follow_the_live_session()
    {
        foreach (bool animate in new[] { false, true })
        foreach (bool idle in new[] { false, true })
        foreach (bool handFree in new[] { false, true })
        foreach (bool secondLock in new[] { false, true })
        {
            using var h = new CoordinatorHarness();
            var p = new Window(h, animate, true);
            Start(h, p, handFree);
            if (!handFree)
            {
                h.Dispatcher.Run(p.Tap);
                Assert.Equal(new DictationState.Recording(false), h.State);
                h.Handle(HotkeyIntent.LockIn);
            }
            Assert.True(p.StopShown);
            p.SetIdle(idle);
            Assert.True(p.StopShown);
            h.Dispatcher.Run(p.Tap);
            Assert.IsType<DictationState.Finalizing>(h.State);
            h.Settle();
            Assert.Equal(PillKind.Success, p.Kind);
            Assert.True(p.Dismissing);
            Assert.False(p.MeterRunning);
            h.Capture = new(h.Time);
            Assert.True(h.Handle(HotkeyIntent.Begin));
            if (secondLock) { h.Handle(HotkeyIntent.LockIn); }
            h.Pump();
            p.Dismiss();
            p.LateDismissal();
            Assert.False(p.Dismissing);
            Assert.Equal(secondLock ? PillKind.ListeningLocked : PillKind.Listening, p.Kind);
            Assert.Equal(animate, p.MeterRunning);
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
            h.Time.Advance(TimeSpan.FromSeconds(1));
            p.Tick();
            Assert.Equal(idle, p.Visible);
            Assert.False(p.Moving);
            Assert.False(p.MeterRunning);
        }
    }

    [Fact]
    public void The_elapsed_timer_survives_locking_and_uses_the_same_origin_for_every_frame()
    {
        foreach (bool animate in new[] { false, true })
        foreach (int lockAt in new[] { -1, 0, 1, 19, 20, 21, 119, 1080 })
        {
            using var h = new CoordinatorHarness();
            var p = new Window(h, animate, true);
            Start(h, p, lockAt == 0);
            for (int tick = 0; tick < 1200; tick++)
            {
                if (tick > 0) { h.Time.Advance(TimeSpan.FromMilliseconds(500)); }
                if (tick > 0 && tick == lockAt) { h.Handle(HotkeyIntent.LockIn); }
                h.Level((tick % 7) / 6f);
                h.Pump();
                p.Tick();
                bool locked = lockAt >= 0 && tick >= lockAt;
                string expected = locked || tick >= 20 ? $"{tick / 120}:{tick / 2 % 60:00}" : "";
                Assert.Equal(expected, p.Timer);
                Assert.Equal(locked, p.StopShown);
                Assert.True(p.BarsInRange);
            }
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
        }
    }

    [Fact]
    public void The_clock_is_independent_of_meter_delivery()
    {
        var lost = new List<string>();
        foreach (bool animate in new[] { false, true })
        foreach (bool locked in new[] { false, true })
        foreach (int start in new[] { 9, 59, 119, 539 })
        {
            using var h = new CoordinatorHarness();
            var p = new Window(h, animate, true);
            Start(h, p, locked);
            for (int i = 0; i < start * 10; i++)
            {
                h.Time.Advance(TimeSpan.FromMilliseconds(100));
                h.Level(i % 2 == 0 ? 0.1f : 0.3f);
                h.Pump();
                p.Tick();
            }
            // The mic may deliver no levels for up to two seconds before
            // the stall detector acts. Let one second elapse in this gap.
            h.Elapse(TimeSpan.FromMilliseconds(1100));
            p.Tick();
            Assert.Equal(start == 539, h.Coordinator.CoachingHint?.Contains("One minute left", StringComparison.Ordinal) == true);
            string expected = $"{(start + 1) / 60}:{(start + 1) % 60:00}";
            if (p.Timer != expected) { lost.Add($"motion={animate}, locked={locked}, start={start}, got='{p.Timer}'"); }
            h.Level(0.31f);
            h.Pump();
            p.Tick();
            Assert.Equal(expected, p.Timer);
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
        }
        Assert.True(lost.Count == 0, $"elapsed display stale in {lost.Count}/16 level gaps. " + string.Join(" | ", lost));
    }

    [Fact]
    public void A_pending_transcription_changes_to_the_slow_state()
    {
        int missing = 0;
        foreach (bool animate in new[] { false, true })
        foreach (bool locked in new[] { false, true })
        {
            using var h = new CoordinatorHarness();
            h.Transcription.Delay = TimeSpan.FromSeconds(15);
            var p = new Window(h, animate, true);
            Start(h, p, locked);
            h.Handle(HotkeyIntent.Finalize);
            h.WaitUntil(() => h.State is DictationState.Transcribing);
            Assert.IsType<DictationState.Transcribing>(h.State);
            Assert.Equal(PillKind.Processing, p.Kind);
            var before = p.Status;
            h.Elapse(TimeoutPolicy.SlowStateUI + TimeSpan.FromMilliseconds(100));
            p.Tick();
            Assert.IsType<DictationState.Transcribing>(h.State);
            if (p.Status == before) { missing++; }
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
        }
        Assert.True(missing == 0, $"no change after the slow deadline in {missing}/4 transcriptions");
    }

    [Fact]
    public void A_slow_message_survives_the_next_stage_and_resets_for_the_next_wait()
    {
        var wrong = new List<string>();
        foreach (bool animate in new[] { false, true })
        foreach (bool locked in new[] { false, true })
        {
            using var h = new CoordinatorHarness();
            h.Capture.StopDelay = TimeoutPolicy.SlowStateUI + TimeSpan.FromSeconds(1);
            h.Transcription.Delay = TimeSpan.FromSeconds(15);
            var p = new Window(h, animate, true);
            Start(h, p, locked);
            h.Handle(HotkeyIntent.Finalize);
            h.Pump();
            p.Tick();
            Assert.IsType<DictationState.Finalizing>(h.State);
            var waits = new List<string> { p.Status };
            h.Elapse(TimeoutPolicy.SlowStateUI - TimeSpan.FromMilliseconds(100));
            p.Tick();
            waits.Add(p.Status);
            h.Elapse(TimeSpan.FromMilliseconds(200));
            p.Tick();
            Assert.IsType<DictationState.Finalizing>(h.State);
            waits.Add(p.Status);
            h.WaitUntil(() => h.State is DictationState.Transcribing);
            Assert.IsType<DictationState.Transcribing>(h.State);
            p.Tick();
            waits.Add(p.Status);
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
            h.Capture = new(h.Time);
            Start(h, p, locked);
            h.Handle(HotkeyIntent.Finalize);
            h.WaitUntil(() => h.State is DictationState.Transcribing);
            p.Tick();
            p.LateStatusTick();
            waits.Add(p.Status);
            string[] expected = ["Transcribing…", "Transcribing…", "Still working…", "Still working…", "Transcribing…"];
            if (!waits.SequenceEqual(expected)) { wrong.Add($"motion={animate}, locked={locked}: {string.Join(" → ", waits)}"); }
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
        }
        Assert.True(wrong.Count == 0, $"slow status wrong in {wrong.Count}/4 waits. " + string.Join(" | ", wrong));
    }

    [Fact]
    public void Moving_focus_does_not_move_the_recording_between_displays()
    {
        foreach (bool animate in new[] { false, true })
        foreach (bool locked in new[] { false, true })
        foreach (var scale in new[] { 1.0, 1.25, 1.5, 1.75, 2.0 })
        foreach (var x in new[] { -1921, 0, 2560 })
        foreach (var y in new[] { -1080, 0, 480 })
        {
            using var h = new CoordinatorHarness();
            var p = new Window(h, animate, true);
            p.Flush();
            p.Select(new ActiveDisplay(x, y, 1921, 1080, scale));
            Start(h, p, locked);
            p.Select(new ActiveDisplay(3420, -50, 1800, 1024, 1.0));
            h.Time.Advance(TimeSpan.FromSeconds(11));
            h.Level(0.51f);
            h.Pump();
            p.Tick();
            h.Time.Advance(TimeSpan.FromSeconds(1));
            p.Tick();
            var rect = p.Bounds;
            Assert.InRange(2 * (rect.X - x) + rect.Width, 1920, 1921);
            Assert.Equal(y + 1080 - (int)(16 * scale), rect.Y + rect.Height);
            Assert.Equal((int)Math.Ceiling(270 * scale), rect.Width);
            Assert.Equal((int)Math.Ceiling(48 * scale), rect.Height);
            Assert.False(p.Moving);
            h.Handle(HotkeyIntent.Cancel);
            h.Pump();
        }
    }
}
