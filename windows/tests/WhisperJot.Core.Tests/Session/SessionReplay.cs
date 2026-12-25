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

using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Core.Tests.Session;

public sealed class SessionReplay
{
    private static readonly KeyStroke Key = new(KeyClass.Hotkey, 163);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void Relock(bool doubleTap)
    {
        using var h = new CoordinatorHarness();
        var r = new HotkeyRouter { DoubleTapLockEnabled = doubleTap };
        h.Handle(HotkeyIntent.Begin);
        h.Handle(HotkeyIntent.LockIn);
        h.Pump();
        var begin = r.KeyDown(Key, TimeSpan.Zero).Effects;
        Assert.True(h.Handle(begin.Intent!.Value, begin.Press));
        Assert.False(HotkeySessionSync.ShouldResetGrammar(h.State));
        if (doubleTap)
        {
            Assert.NotNull(r.KeyUp(Key, TimeSpan.FromMilliseconds(90)).Effects.ArmTimer);
            h.Handle(r.KeyDown(Key, TimeSpan.FromMilliseconds(210)).Effects.Intent!.Value, r.Processor.Press);
        }
        else
        {
            h.Handle(r.KeyDown(new(KeyClass.Space, 32), TimeSpan.FromSeconds(1)).Effects.Intent!.Value, r.Processor.Press);
        }
        Assert.Null(r.KeyUp(Key, TimeSpan.FromSeconds(2)).Effects.Intent);
        h.Pump();
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void BeforeHookDrains()
    {
        using var h = new CoordinatorHarness();
        var r = new HotkeyRouter();
        h.Handle(r.KeyDown(Key, TimeSpan.Zero).Effects.Intent!.Value, r.Processor.Press);
        h.Pump();
        h.Handle(r.KeyDown(new(KeyClass.Space, 32), TimeSpan.FromSeconds(1)).Effects.Intent!.Value, r.Processor.Press);
        r.KeyUp(Key, TimeSpan.FromSeconds(2));
        r.UpdateSession(h.Coordinator.HotkeySession);
        h.Capture.RaiseEngineDied("gone");
        h.Settle();
        Assert.True(h.State.IsTerminal);
        r.UpdateSession(h.Coordinator.HotkeySession);
        var copy = new HotkeyRouter();
        copy.UpdateSession(h.Coordinator.HotkeySession);
        Assert.False(copy.KeyDown(new(KeyClass.Escape, 27), TimeSpan.FromSeconds(3)).Consume);
        Assert.Equal(HotkeyIntent.Begin, r.KeyDown(Key, TimeSpan.FromSeconds(3)).Effects.Intent);
    }

    [Fact]
    public void AlreadyClassifiedStopExplainsWhyNoRecordingStarted()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin, 1);
        h.Handle(HotkeyIntent.LockIn, 1);
        h.Handle(HotkeyIntent.Cancel);
        Assert.False(h.Handle(HotkeyIntent.Finalize, 1));
        Assert.Equal("Recording already ended — press again to dictate", h.Coordinator.CoachingHint);
    }

    [Fact]
    public void OldRelease()
    {
        var probe = new TaskCompletionSource<bool>();
        using var h = new CoordinatorHarness(secureFieldProbe: (_, _) => probe.Task);
        var r = new HotkeyRouter();
        h.Handle(r.KeyDown(Key, TimeSpan.Zero).Effects.Intent!.Value, r.Processor.Press);
        h.Pump();
        probe.SetResult(true);
        h.Pump();
        Assert.IsType<Cancelled>(h.State);
        h.Capture = new FakeCapture(h.Time);
        // Keep the second probe pending.
        probe = new TaskCompletionSource<bool>();
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Handle(HotkeyIntent.LockIn);
        h.Pump();
        Assert.Equal(new Recording(true), h.State);
        h.Handle(r.KeyUp(Key, TimeSpan.FromSeconds(1)).Effects.Intent!.Value, r.Processor.Press);
        Assert.Equal(new Recording(true), h.State);
        h.Settle();
    }

    [Fact]
    public void InlineSecure()
    {
        using var h = new CoordinatorHarness(secureFieldProbe: (_, _) => Task.FromResult(true));
        Assert.False(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        Assert.IsType<Cancelled>(h.State);
        Assert.False(h.Capture.Started);
        Assert.False(h.Coordinator.NeedsTerminationGrace);
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        Assert.False(h.Coordinator.NeedsTerminationGrace);
    }

    [Fact]
    public void Quit()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.RunToCompletion(h.Coordinator.PrepareForTerminationAsync);
        Assert.IsType<Finalizing>(h.State);
        Assert.Equal(1, h.Capture.StopCount);
    }

    [Fact]
    public void QuitWhileCancelling()
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Capture.StopDelay = TimeSpan.FromSeconds(1);
        h.Handle(HotkeyIntent.Cancel);
        h.Pump();
        Task? quit = null;
        h.Dispatcher.Run(() => quit = h.Coordinator.PrepareForTerminationAsync());
        Assert.False(quit!.IsCompleted);
        h.Capture = new FakeCapture(h.Time);
        Assert.False(h.Handle(HotkeyIntent.Begin));
        Assert.Equal("Can’t start dictation while quitting", h.Coordinator.CoachingHint);
        h.Pump();
        h.Elapse(TimeSpan.FromSeconds(2));
        Assert.True(quit.IsCompletedSuccessfully);
        Assert.False(h.Capture.Started);
        Assert.Equal(0, h.Capture.StopCount);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void ExpiredBeforePost(bool hardCap)
    {
        using var h = new CoordinatorHarness();
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        h.Elapse(TimeSpan.FromSeconds(5)); // flush the slow microphone hint
        var remaining = DictationCoordinator.RecordingWarn - TimeSpan.FromSeconds(5);
        if (hardCap)
        {
            h.Time.Advance(remaining);
            h.Pump();
            remaining = DictationCoordinator.RecordingCap - DictationCoordinator.RecordingWarn;
        }
        h.Dispatcher.HoldPublications = true;
        h.Time.Advance(remaining);
        h.Dispatcher.HoldPublications = false;
        h.Handle(HotkeyIntent.Cancel);
        h.Capture = new FakeCapture(h.Time);
        h.Handle(HotkeyIntent.Begin);
        h.Pump();
        Assert.Equal(new Recording(false), h.State);
        Assert.Equal(1, h.Dispatcher.PublishPaused());
        h.Pump();
        if (hardCap)
        {
            Assert.Equal(new Recording(false), h.State);
            Assert.Equal(0, h.Capture.StopCount);
        }
        else
        {
            Assert.NotEqual("One minute left — 10-minute limit", h.Coordinator.CoachingHint);
        }
    }
}
