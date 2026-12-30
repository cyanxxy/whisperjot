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

using WhisperJot.Core.Audio;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Session;
using WhisperJot.Core.Tests.Session;
using static WhisperJot.Platform.Windows.WasapiCapture;
using static WhisperJot.Core.Session.DictationState;

namespace WhisperJot.Platform.Windows;

public sealed class RecoveryTests
{
    private static void Idle(Rig r, int milliseconds)
    {
        while (milliseconds > 0)
        {
            int interval = Math.Min(100, milliseconds);
            r.Ticks.Enqueue(new Tick(Delay: interval));
            milliseconds -= interval;
        }
    }

    private static void Break(Rig r, int cause)
    {
        if (cause == 0) { Idle(r, 2000); }
        else { r.Ticks.Enqueue(new Tick(Delay: 10, Loss: cause)); }
    }

    private static void Finish(Rig r)
    {
        r.Ticks.Enqueue(new Tick(Delay: 5, Stop: true));
        r.Ticks.Enqueue(new Tick(Delay: 7));
    }

    private static void Released(Rig r)
    {
        Assert.True(r.Capture.Ended);
        Assert.Equal(0, r.Active);
        Assert.Equal(r.Acquired, r.Closed);
        Assert.Equal(r.Reads, r.Released);
        Assert.Empty(r.Opens);
        Assert.Empty(r.Ticks);
    }

    [Fact]
    public void All_restart_paths_release_the_stream_and_preserve_backoff()
    {
        int cases = 0;
        // A digit gives the cause (stall or three lost-device statuses)
        // and the attempt that finally succeeds. Finish normally or
        // incur one more fault at which recovery fails completely.
        for (int successes = 0; successes <= 3; successes++)
        {
            for (int code = 0; code < 1 << (4 * successes); code++)
            {
                for (int last = -1; last < 4; last++)
                {
                    var r = new Rig();
                    var attempts = new List<long> { 0 };
                    var changes = new List<string>();
                    long elapsed = 0;
                    r.Opens.Enqueue(0);
                    for (int i = 0; i < successes + (last >= 0 ? 1 : 0); i++)
                    {
                        bool end = i == successes;
                        int digit = code >> (4 * i);
                        int cause = end ? last : digit & 3;
                        Break(r, cause);
                        elapsed += cause == 0 ? 2000 : 10;
                        if (i == 3) { break; }
                        int attemptsNeeded = end ? 4 : 1 + ((digit >> 2) & 3);
                        int[] offsets = [0, 150, 550, 1550];
                        for (int j = 0; j < attemptsNeeded; j++)
                        {
                            attempts.Add(elapsed + offsets[j]);
                            r.Opens.Enqueue(!end && j + 1 == attemptsNeeded ? 0 : -1);
                        }
                        elapsed += offsets[attemptsNeeded - 1];
                        if (!end)
                        {
                            changes.Add(cause == 0 ? "Microphone restarted — still recording" : "Microphone changed — still recording");
                        }
                    }
                    if (last == -1) { Finish(r); elapsed += 12; }
                    Assert.True(r.Capture.RunLoop().IsCompletedSuccessfully);
                    Released(r);
                    Assert.Equal(attempts, r.Attempts);
                    Assert.Equal(elapsed, r.Elapsed);
                    Assert.Equal(changes, r.Changes);
                    if (last == -1) { Assert.Empty(r.Deaths); }
                    else { Assert.Equal(last == 0 ? "The microphone stopped sending sound" : "The microphone was disconnected", Assert.Single(r.Deaths)); }
                    cases++;
                }
            }
        }
        Assert.Equal(21_845, cases);
    }

    [Fact]
    public async Task Initial_errors_are_classified_and_unrelated_stream_errors_end_capture()
    {
        foreach (var (code, expected) in new[] {
            (unchecked((int)0x80070490), AudioCaptureError.NoMicrophone),
            (-2, AudioCaptureError.AccessDenied), (-1, AudioCaptureError.EngineFailed) })
        {
            var r = new Rig();
            r.Opens.Enqueue(code);
            var error = await Assert.ThrowsAsync<AudioCaptureException>(() => r.Capture.RunLoop());
            Assert.Equal(expected, error.Error);
            Assert.Empty(r.Deaths);
            Released(r);
        }
        var fatal = new Rig();
        fatal.Opens.Enqueue(0);
        Break(fatal, 4);
        await fatal.Capture.RunLoop();
        Assert.Equal("The microphone stopped working", Assert.Single(fatal.Deaths));
        Released(fatal);
    }

    [Fact]
    public void Stop_interrupts_each_reopen_wait()
    {
        for (int prior = 0; prior <= 2; prior++)
        {
            for (int cause = 0; cause < 4; cause++)
            {
                for (int slot = 1; slot <= 3; slot++)
                {
                    var r = new Rig();
                    r.Opens.Enqueue(0);
                    for (int i = 0; i < prior; i++)
                    {
                        Break(r, 1);
                        r.Opens.Enqueue(0);
                    }
                    Break(r, cause);
                    for (int i = 0; i < slot; i++) { r.Opens.Enqueue(-1); }
                    long stopped = -1;
                    r.At = edge =>
                    {
                        if (edge == "backoff" && r.Delays.Count == slot)
                        {
                            stopped = r.Elapsed;
                            r.RequestStop();
                        }
                    };
                    Assert.True(r.Capture.RunLoop().IsCompletedSuccessfully);
                    Assert.Equal(stopped, r.Elapsed);
                    Assert.Equal(slot, r.Delays.Count);
                    Assert.Equal(1 + prior + slot, r.Attempts.Count);
                    Assert.Equal(prior, r.Changes.Count);
                    Released(r);
                }
            }
        }
    }

    [Fact]
    public async Task Last_packet_at_the_deadline_resets_stall_and_stop_drains_the_next_wait()
    {
        using var sandbox = new CoordinatorHarness();
        Directory.CreateDirectory(sandbox.Sandbox);
        foreach (int arrival in new[] { 1, 100, 101, 1899, 1900, 1999, 2000 })
        {
            for (int groups = 1; groups <= 3; groups++)
            {
                var r = new Rig();
                r.Opens.Enqueue(0);
                var sent = new List<byte>();
                var expected = new List<short>();
                for (short i = 1; i <= groups; i++)
                {
                    Idle(r, Math.Max(0, arrival - 100));
                    r.Ticks.Enqueue(new Tick(Math.Min(arrival, 100), Frames: 1600, Value: i, Stop: i == groups));
                    expected.AddRange(Enumerable.Repeat(i, 1600));
                }
                r.Ticks.Enqueue(new Tick(100, Frames: 37, Value: 4));
                expected.AddRange(Enumerable.Repeat((short)4, 37));
                string path = Path.Combine(sandbox.Sandbox, $"stop-{arrival}-{groups}.pcm");
                var start = r.Capture.StartAsync(path, data => sent.AddRange(data.ToArray()), TestContext.Current.CancellationToken);
                r.Capture.Dispatch();
                await start;
                var result = await r.Capture.StopAsync();
                Released(r);
                Assert.Equal(groups * arrival + 100, r.Elapsed);
                Assert.Empty(r.Changes);
                Assert.Empty(r.Deaths);
                Assert.Equal(expected.Count, result.FramesWritten);
                Assert.Equal(expected.SelectMany(BitConverter.GetBytes), sent);
                Assert.Equal(sent.ToArray(), await File.ReadAllBytesAsync(path, TestContext.Current.CancellationToken));
                await Assert.ThrowsAsync<InvalidOperationException>(r.Capture.StopAsync);
            }
        }
    }

    [Fact]
    public async Task A_start_returning_after_stop_cannot_activate_a_microphone()
    {
        using var sandbox = new CoordinatorHarness();
        Directory.CreateDirectory(sandbox.Sandbox);
        var late = new List<string>();
        foreach (bool cancel in new[] { true, false })
        {
            var r = new Rig();
            r.Opens.Enqueue(0);
            r.Ticks.Enqueue(new Tick(10, Frames: 1600, Value: 20));
            using var token = new CancellationTokenSource();
            string path = Path.Combine(sandbox.Sandbox, $"late-{cancel}.pcm");
            int sent = 0;
            var start = r.Capture.StartAsync(path, data => sent += data.Length, token.Token);
            if (cancel)
            {
                token.Cancel();
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => start);
            }
            else
            {
                r.StartClock.Advance(TimeSpan.FromMilliseconds(4999));
                Assert.False(start.IsCompleted);
                r.StartClock.Advance(TimeSpan.FromMilliseconds(1));
                var error = await Assert.ThrowsAsync<AudioCaptureException>(() => start);
                Assert.Equal(AudioCaptureError.EngineFailed, error.Error);
            }
            var stop = r.Capture.StopAsync();
            r.Clock.Advance(TimeSpan.FromMilliseconds(2999));
            Assert.False(stop.IsCompleted);
            r.Clock.Advance(TimeSpan.FromMilliseconds(1));
            var summary = await stop.WaitAsync(TestContext.Current.CancellationToken);
            Assert.Equal(0, summary.FramesWritten);
            Assert.True(r.Capture.Stopping);
            Assert.False(r.Capture.Ended);
            r.Capture.Dispatch();
            Assert.True(r.Capture.Ended);
            Assert.Equal(r.Acquired, r.Closed);
            Assert.Equal(0, new FileInfo(path).Length);
            Assert.Equal(0, sent);
            if (r.Acquired != 0 || r.Reads != 0)
            {
                late.Add($"cancel={cancel}, activations={r.Acquired}, reads={r.Reads}");
            }
        }
        Assert.True(late.Count == 0, string.Join(" | ", late));
    }

    [Fact]
    public async Task Cancellation_or_timeout_during_open_disposes_the_late_result_without_reading()
    {
        using var sandbox = new CoordinatorHarness();
        Directory.CreateDirectory(sandbox.Sandbox);
        foreach (bool cancel in new[] { true, false })
        {
            using var token = new CancellationTokenSource();
            var r = new Rig();
            r.Opens.Enqueue(0);
            r.At = edge =>
            {
                if (edge != "activate") { return; }
                if (cancel) { token.Cancel(); }
                else { r.StartClock.Advance(TimeSpan.FromSeconds(5)); }
            };
            string path = Path.Combine(sandbox.Sandbox, $"abandoned-{cancel}.pcm");
            var start = r.Capture.StartAsync(path, cancellationToken: token.Token);
            r.Capture.Dispatch();
            if (cancel) { await Assert.ThrowsAnyAsync<OperationCanceledException>(() => start); }
            else { await Assert.ThrowsAsync<AudioCaptureException>(() => start); }
            var result = await r.Capture.StopAsync();
            Assert.Equal(0, result.FramesWritten);
            Assert.Equal(0, new FileInfo(path).Length);
            Assert.Equal(1, r.Acquired);
            Assert.Equal(0, r.Reads);
            Assert.Empty(r.Deaths);
            Assert.Empty(r.Changes);
            Released(r);
        }
    }

    [Fact]
    public async Task Stop_during_initial_or_recovery_open_cannot_revive_the_device()
    {
        using var sandbox = new CoordinatorHarness();
        Directory.CreateDirectory(sandbox.Sandbox);
        foreach (bool recovery in new[] { true, false })
        {
            var r = new Rig();
            r.Opens.Enqueue(0);
            if (recovery)
            {
                r.Ticks.Enqueue(new Tick(10, Frames: 8000, Value: 6000));
                Break(r, 1);
                r.Opens.Enqueue(0);
            }
            Task<AudioCaptureResult>? stop = null;
            r.At = edge =>
            {
                if (edge == "activate" && r.Acquired == (recovery ? 1 : 0)) { stop = r.Capture.StopAsync(); }
            };
            string path = Path.Combine(sandbox.Sandbox, $"stop-open-{recovery}.pcm");
            var start = r.Capture.StartAsync(path, cancellationToken: TestContext.Current.CancellationToken);
            r.Capture.Dispatch();
            if (recovery) { await start; }
            else { await Assert.ThrowsAnyAsync<OperationCanceledException>(() => start); }
            Assert.NotNull(stop);
            var result = await stop.WaitAsync(TestContext.Current.CancellationToken);
            Released(r);
            Assert.Equal(recovery ? 8000 : 0, result.FramesWritten);
            Assert.Equal(2 * result.FramesWritten, new FileInfo(path).Length);
            Assert.Equal(recovery ? 2 : 1, r.Acquired);
            Assert.Equal(recovery ? 1 : 0, r.Reads);
            Assert.Equal(r.Reads, r.Returned);
            Assert.Empty(r.Deaths);
            Assert.Empty(r.Changes);
            if (recovery) { Assert.Equal([0.5], result.GapMarkers); }
            else { Assert.Empty(result.GapMarkers); }
        }
    }

    [Fact]
    public void A_terminal_notice_during_startup_cannot_leave_a_dead_session_recording()
    {
        var missed = new List<string>();
        foreach (bool write in new[] { true, false })
        foreach (bool locked in new[] { true, false })
        foreach (bool early in new[] { true, false })
        foreach (bool hasAudio in new[] { true, false })
        {
            using var h = new CoordinatorHarness();
            h.Capture.StartDelay = TimeSpan.FromMilliseconds(100);
            if (!hasAudio) { h.Capture.Result = new AudioCaptureResult(0, TimeSpan.Zero, []); }
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            Assert.IsType<Warming>(h.State);
            if (locked) { h.Handle(HotkeyIntent.LockIn); }
            if (!early) { h.Elapse(TimeSpan.FromMilliseconds(120)); }
            if (write) { h.Capture.RaiseWriteFailed(); }
            else { h.Capture.RaiseEngineDied("The microphone was disconnected"); }
            h.Elapse(TimeSpan.FromSeconds(4));
            if (h.State is Recording)
            {
                missed.Add($"write={write}, lock={locked}, early={early}, audio={hasAudio}");
                h.Handle(HotkeyIntent.Cancel);
                h.Pump();
                continue;
            }
            Assert.True(h.State.IsTerminal);
            Assert.Equal(1, h.Capture.StopCount);
            Assert.Equal(hasAudio ? 1 : 0, h.Transcription.Calls);
            if (hasAudio) { Assert.Equal(write ? "disk_write" : "engine_died", h.Updates[^1].ErrorCode); }
        }
        Assert.True(missed.Count == 0, $"{missed.Count}/16 still recording: " + string.Join(" | ", missed));
    }

    [Fact]
    public async Task Production_loop_failures_reach_the_owner_on_both_sides_of_start_publication()
    {
        var missed = new List<string>();
        var token = TestContext.Current.CancellationToken;
        foreach (bool early in new[] { false, true })
        foreach (int cause in Enumerable.Range(0, 6))
        {
            var r = new Rig();
            var terminal = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            using var h = new CoordinatorHarness(device: r.Capture);
            r.Opens.Enqueue(0);
            r.Ticks.Enqueue(new Tick(Delay: 10, Frames: 8000, Value: 6000));
            if (cause == 5)
            {
                r.GoodWritesLeft = 1;
                for (int i = 0; i < 3; i++) { r.Ticks.Enqueue(new Tick(10, Frames: 1600, Value: 6001)); }
                Finish(r);
            }
            else
            {
                Break(r, cause);
                if (cause < 4)
                {
                    for (int i = 0; i < 4; i++) { r.Opens.Enqueue(-1); }
                }
            }

            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            Assert.IsType<Warming>(h.State);
            // Subscribe after WireCaptureEvents. When the signal arrives,
            // the owner's copy of the fault is already in its dispatcher.
            r.Capture.EngineDied += (_, _) => terminal.TrySetResult();
            r.Capture.WriteFailed += (_, _) => terminal.TrySetResult();
            h.Dispatcher.HoldPublications = true;
            bool pending = true;
            r.At = edge =>
            {
                if (edge != "wait" || !pending) { return; }
                pending = false;
                // Wait for the opening continuation to reach Post. The
                // timeout is a harness guard, not a simulated device wait.
                if (!SpinWait.SpinUntil(() => h.Dispatcher.Paused.Task.IsCompleted, TimeSpan.FromSeconds(5)))
                {
                    throw new TimeoutException("no start publication");
                }
                h.Dispatcher.HoldPublications = false;
                if (!early) { h.Dispatcher.PublishPaused(); h.Pump(); }
            };
            r.Capture.Dispatch();
            Released(r);
            Assert.True(h.Dispatcher.Paused.Task.IsCompleted);
            await terminal.Task.WaitAsync(TimeSpan.FromSeconds(5), token);
            h.Pump();
            if (early)
            {
                Assert.Equal(1, h.Dispatcher.PublishPaused());
                h.Pump();
            }
            h.Elapse(TimeSpan.FromSeconds(4));
            if (h.State is Recording)
            {
                missed.Add($"cause={cause}, early={early}");
                h.Handle(HotkeyIntent.Cancel);
            }
            await FinishOwnerAsync(h, r, token);
            if (h.State is not Cancelled)
            {
                Assert.Equal("clean", h.Inserter.InsertedText);
                Assert.Equal(cause == 5 ? "disk_write" : "engine_died", h.Updates[^1].ErrorCode);
            }
        }
        Assert.True(missed.Count == 0, $"{missed.Count}/12 missed loop failures: " + string.Join(" | ", missed));
    }

    private static async Task FinishOwnerAsync(CoordinatorHarness h, Rig r, CancellationToken token)
    {
        var deadline = TimeProvider.System.GetTimestamp();
        while ((!h.State.IsTerminal || h.Coordinator.NeedsTerminationGrace)
               && TimeProvider.System.GetElapsedTime(deadline) < TimeSpan.FromSeconds(5))
        {
            token.ThrowIfCancellationRequested();
            await Task.Yield();
            h.Pump();
        }
        Assert.True(h.State.IsTerminal);
        Assert.False(h.Coordinator.NeedsTerminationGrace);
        await r.Capture.Drain.WaitAsync(TimeSpan.FromSeconds(5), token);
    }

    [Fact]
    public async Task Owner_revokes_activation_before_a_late_open_can_start_streaming()
    {
        foreach (bool quit in new[] { false, true })
        foreach (bool released in new[] { false, true })
        {
            var r = new Rig();
            using var h = new CoordinatorHarness(device: r.Capture);
            r.Opens.Enqueue(0);
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Elapse(TimeSpan.FromSeconds(1));
            Assert.IsType<Warming>(h.State);
            if (released)
            {
                h.Handle(HotkeyIntent.Finalize);
                Assert.IsType<Finalizing>(h.State);
            }
            bool abandoned = false;
            r.At = edge =>
            {
                if (edge != "activate") { return; }
                h.Dispatcher.Run(quit ? h.Coordinator.BeginTermination : h.Coordinator.WorkstationLocked);
                // Stream.Open checks this before IAudioClient.Start, without
                // waiting for another turn of the owner's dispatcher.
                abandoned = r.Capture.Abandoned;
            };
            r.Capture.Dispatch();
            Assert.True(abandoned);
            Assert.Equal(0, r.Reads);
            Assert.DoesNotContain("wait", r.Edges);
            Released(r);
            Task? shutdown = null;
            if (quit) { h.Dispatcher.Run(() => shutdown = h.Coordinator.PrepareForTerminationAsync()); }
            await FinishOwnerAsync(h, r, TestContext.Current.CancellationToken);
            h.Pump();
            Assert.True(shutdown?.IsCompletedSuccessfully ?? true);
            Assert.True(r.Capture.Stopping);
            Assert.Equal(0, h.Transcription.Calls);
            Assert.Single(h.Discarded);
            Assert.Equal(new Failed(DictationFailure.NoAudio), h.State);
        }
    }

    [Fact]
    public async Task Esc_during_open_cannot_start_the_device_after_teardown()
    {
        var r = new Rig();
        using var h = new CoordinatorHarness(device: r.Capture);
        r.Opens.Enqueue(0);
        r.Ticks.Enqueue(new Tick(10, Frames: 1600, Value: 6000));
        Assert.True(h.Handle(HotkeyIntent.Begin));
        h.Pump();
        Assert.IsType<Warming>(h.State);
        string folder = h.Coordinator.ActiveSessionFolder!;
        Assert.True(h.Handle(HotkeyIntent.Cancel));
        h.Pump();
        Assert.True(r.Capture.Stopping);
        Assert.True(h.Coordinator.NeedsTerminationGrace);
        r.Clock.Advance(TimeSpan.FromSeconds(3));
        await FinishOwnerAsync(h, r, TestContext.Current.CancellationToken);
        Assert.IsType<Cancelled>(h.State);
        Assert.False(Directory.Exists(folder));
        Assert.False(r.Capture.Ended);
        r.Capture.Dispatch();
        h.Pump();
        Assert.True(r.Capture.Ended);
        Assert.Equal(r.Acquired, r.Closed);
        Assert.Equal(0, h.Transcription.Calls);
        Assert.False(Directory.Exists(folder));
        Assert.True(r.Acquired == 0 && r.Reads == 0, $"after Esc: activations={r.Acquired}, reads={r.Reads}");
    }

    [Fact]
    public async Task The_caller_learns_when_the_stop_deadline_drops_a_pending_tail()
    {
        var missed = new List<int>();
        var token = TestContext.Current.CancellationToken;
        foreach (int delay in new[] { 0, 100, 1999, 2000, 2999, 3000, 3500 })
        {
            using var h = new CoordinatorHarness();
            var warnings = new List<MissingWords>();
            h.Coordinator.WordsMissing += (_, e) => warnings.Add(e.Why);
            Assert.True(h.Handle(HotkeyIntent.Begin));
            h.Pump();
            string folder = h.Coordinator.ActiveSessionFolder!;
            string path = WhisperJot.Core.Storage.FileLayout.AudioPcm(folder);
            var r = new Rig();
            r.Opens.Enqueue(0);
            r.Ticks.Enqueue(new Tick(10, Frames: 8000, Value: 6000));
            r.Ticks.Enqueue(new Tick(10, Frames: 1600, Value: 5000));
            if (delay < 2000) { r.Ticks.Enqueue(new Tick(10)); }
            Task<AudioCaptureResult>? stop = null;
            bool returned = false;
            r.At = edge =>
            {
                if (edge != "read" || r.Reads != 1) { return; }
                // GetNextPacketSize has already announced the second packet.
                // Keep GetBuffer pending while the caller stops recording.
                stop = r.Capture.StopAsync();
                r.Clock.Advance(TimeSpan.FromMilliseconds(delay));
                if (delay >= 3000)
                {
                    returned = SpinWait.SpinUntil(() => stop.IsCompleted, TimeSpan.FromSeconds(5));
                }
            };
            var sent = new List<byte>();
            var start = r.Capture.StartAsync(path, data => sent.AddRange(data.ToArray()), token);
            r.Capture.Dispatch();
            await start;
            Assert.NotNull(stop);
            Assert.Equal(delay >= 3000, returned);
            var summary = await stop.WaitAsync(TimeSpan.FromSeconds(5), token);
            Released(r);
            Assert.Equal(2, r.Reads);
            Assert.Equal(r.Reads, r.Rented);
            Assert.Equal(r.Rented, r.Returned);
            Assert.Equal(delay < 3000 ? 9600 : 8000, summary.FramesWritten);
            Assert.Equal(2 * summary.FramesWritten, sent.Count);
            Assert.Equal(sent.ToArray(), await File.ReadAllBytesAsync(path, token));
            h.Capture.Result = summary;
            h.Handle(HotkeyIntent.Finalize);
            h.Settle();
            Assert.Equal("clean", h.Inserter.InsertedText);
            Assert.Equal(summary.GapMarkers, CoordinatorHarness.ReadMeta(folder)!.GapMarkers);
            if (delay < 3000)
            {
                Assert.Empty(summary.GapMarkers);
                Assert.Empty(warnings);
            }
            else { Assert.Equal([0.5], summary.GapMarkers); }
            if (summary.FramesWritten < 9600 && warnings is not [MissingWords.MicrophoneDroppedOut])
            {
                missed.Add(delay);
            }
        }
        Assert.True(missed.Count == 0, "tail lost with no warning at ms " + string.Join(", ", missed));
    }
}
