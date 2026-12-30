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
using Windows.Win32;
using Windows.Win32.UI.Input.KeyboardAndMouse;
using WhisperJot.Core.History;
using WhisperJot.Core.Hotkey;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;
using WhisperJot.Core.Storage;
using WhisperJot.Core.Tests.Insertion;
using WhisperJot.Core.Tests.Session;
using WhisperJot.Platform.Windows;

internal sealed partial class Workstation
{
    internal void Deliver(uint message, nuint kind) => Raise(message, kind);
}

internal enum Order { ReleaseFirst, LockFirst, StillHeld }

// The watcher posts work to the owner, then a refresh to the hook
// thread. The hook can still post a release first when it saw the key
// go up, or its periodic refresh repaired the release, just before the
// watcher's notice. Model the instant of the physical release
// separately from the owner's FIFO.
internal sealed partial class SimulatedHook
{
    private readonly HotkeyKeyboard _keyboard;
    private readonly HashSet<PhysicalKey> _held = [];
    private readonly Action<HotkeyIntent, int> _post;
    private readonly Order _order;
    private TimeSpan Now { get; set; }
    internal List<bool> Refreshes { get; } = [];

    internal SimulatedHook(HotkeyKey key, Order order, Action<HotkeyIntent, int> post)
    {
        _keyboard = new HotkeyKeyboard(key, _held.Contains);
        _order = order;
        _post = post;
    }

    private void Emit(HotkeyEffects effects)
    {
        if (effects.Intent is { } intent) { _post(intent, effects.Press); }
    }

    private void Down(PhysicalKey key)
    {
        Emit(_keyboard.KeyDown(key, (int)key, Now).Effects);
        _held.Add(key);
    }

    private void Up(PhysicalKey key)
    {
        Emit(_keyboard.KeyUp(key, (int)key, Now).Effects);
        _held.Remove(key);
    }

    internal void Hold(bool locked)
    {
        var key = _keyboard.Key;
        if (key.IsCombo())
        {
            Down(key == HotkeyKey.AltSpace ? PhysicalKey.LeftAlt : PhysicalKey.LeftControl);
            var trigger = key == HotkeyKey.ControlWin ? PhysicalKey.LeftWin : PhysicalKey.Space;
            Down(trigger);
            Up(trigger);
        }
        else
        {
            Down(HotkeyKeyboard.SingleKey(key));
        }
        Now = TimeSpan.FromSeconds(1.25);
        if (locked)
        {
            Down(PhysicalKey.Space);
            Up(PhysicalKey.Space);
        }
    }

    internal void ResetGrammar(int press) => _keyboard.Router.ResetGrammar(press);

    internal void Refresh(bool afterAbsence = false)
    {
        Refreshes.Add(afterAbsence);
        if (afterAbsence || _order != Order.StillHeld) { _held.Clear(); }
        if (afterAbsence || _order != Order.LockFirst) { Reinstall(afterAbsence); }
    }

    internal void FinishRefresh()
    {
        if (_order == Order.LockFirst) { Reinstall(false); }
    }

    // The 30-second refresh timer, which is not a watcher request.
    internal void RefreshBeforeNotice()
    {
        if (_order != Order.ReleaseFirst) { return; }
        _held.Clear();
        Reinstall(false);
    }
}

internal sealed partial class Bridge
{
    private readonly TestDispatcher _owner;
    private readonly Workstation _workstation = new();
    internal SimulatedHook Hook { get; }
    private DictationCoordinator Coordinator { get; }

    internal Bridge(HotkeyKey key, Order order, TestDispatcher owner, DictationCoordinator coordinator)
    {
        _owner = owner;
        Coordinator = coordinator;
        Hook = new SimulatedHook(key, order, OnHotkeyIntent);
        Bind();
    }

    // WM_WTSSESSION_CHANGE, WM_POWERBROADCAST and PBT_APMSUSPEND,
    // Microsoft Learn, checked 2026-12-26. No native window is created.
    internal void Leave(bool sleep)
    {
        Hook.RefreshBeforeNotice();
        if (sleep) { _workstation.Deliver(0x218, 4); }
        else { _workstation.Deliver(0x2b1, 7); }
        Hook.FinishRefresh();
    }

    internal void Resume(bool sleep)
    {
        if (sleep) { _workstation.Deliver(0x218, 0x12); }
        else { _workstation.Deliver(0x2b1, 8); }
    }
}

public sealed class WorkstationTests
{
    [Fact]
    public void Recognized_messages_are_disjoint()
    {
        foreach (uint message in new uint[] { 0x2B1, 0x218, 0x113, 0 })
        {
            for (nuint kind = 0; kind <= 32; kind++)
            {
                var workstation = new Workstation();
                var calls = new List<string>();
                workstation.Locked += (_, _) => calls.Add("lock");
                workstation.Unlocked += (_, _) => calls.Add("unlock");
                workstation.Suspending += (_, _) => calls.Add("suspend");
                workstation.Resumed += (_, _) => calls.Add("resume");
                workstation.Deliver(message, kind);
                var expected = (message, kind) switch
                {
                    (0x2b1, 7) => "lock", (0x2b1, 8) => "unlock",
                    (0x218, 4) => "suspend", (0x218, 7 or 0x12) => "resume",
                    _ => null,
                };
                Assert.Equal(expected is null ? [] : new[] { expected }, calls);
            }
        }
    }

    [Fact]
    public void Absence_between_input_calls_stops_new_presses_but_finishes_releases()
    {
        foreach (bool quit in new[] { false, true })
        foreach (bool paste in new[] { false, true })
        {
            using var temp = new DirectoryFixture();
            var owner = new TestDispatcher();
            var clock = new FakeTimeProvider();
            var keyboard = new SendInputKeyboard(clock);
            var front = new FakeForeground();
            using var paster = new ClipboardPaster(new FakeClipboard(), keyboard, clock);
            var ladder = new InsertionCoordinator(paster, keyboard, new FakeFocus(FocusVerdict.InTarget),
                front, new FakeKeyboardState(), time: clock);
            var text = paste ? "one\ntwo" : new string('x', 33);
            var speech = new FakeTranscription(clock) { Result = new(text, text, "test") };
            using var c = new DictationCoordinator(owner, new DictationCoordinatorDependencies(
                () => new FakeCapture(clock), speech, ladder, temp.Layout) { Time = clock });
            var bridge = new Bridge(HotkeyKeyPolicy.Default, Order.LockFirst, owner, c);
            var batches = new List<KEYBDINPUT[]>();
            Recorder.Capture = keys => { batches.Add(keys); return keys.Length; };
            try
            {
                owner.Run(() => c.Handle(HotkeyIntent.Begin));
                owner.Pump();
                var folder = c.ActiveSessionFolder!;
                owner.Run(() => c.Handle(HotkeyIntent.Finalize));
                owner.Pump();
                Assert.IsType<DictationState.Inserting>(c.State);
                Assert.Single(batches);
                Task? shutdown = null;
                if (quit) { owner.Run(() => shutdown = c.PrepareForTerminationAsync()); }
                else { bridge.Leave(false); bridge.Resume(false); }
                owner.Pump();
                if (paste && quit) { Assert.False(shutdown!.IsCompleted); }
                clock.Advance(TimeSpan.FromMilliseconds(20));
                owner.Pump();
                Assert.True(shutdown?.IsCompletedSuccessfully ?? true);
                if (paste)
                {
                    Assert.Equal(2, batches.Count);
                    Assert.All(batches[0], k => Assert.False(k.Up));
                    Assert.All(batches[1], k => Assert.True(k.Up));
                    Assert.Equal(batches[0].Reverse().Select(k => k.wVk), batches[1].Select(k => k.wVk));
                }
                else
                {
                    Assert.Equal(32, Assert.Single(batches).Count(k => !k.Up));
                }
                Assert.Equal(paste ? SessionStatus.Inserted : SessionStatus.AwaitingChip, SessionMetaFile.TryRead(folder)?.Status);
                Assert.Equal(text, c.LastResult);
            }
            finally { Recorder.Capture = null; }
        }
    }

    [Fact]
    public void Workstation_arrives_first_or_the_key_remains_down() =>
        Check([Order.LockFirst, Order.StillHeld]);

    [Fact]
    public void Refresh_detects_the_release_before_the_owner_gets_the_lock() =>
        Check([Order.ReleaseFirst]);

    private static void Check(Order[] orders)
    {
        var violations = new List<string>();
        var flags = new[] { false, true };
        int count = 0;
        foreach (var order in orders)
        foreach (var binding in HotkeyKeyPolicy.All)
        foreach (bool sleep in flags)
        foreach (bool locked in flags)
        foreach (bool delayed in flags)
        foreach (int? destination in new int?[] { null, 41, 42 })
        {
            count++;
            var trace = $"{binding} {order} suspend={sleep} locked={locked} delayed={delayed} target={destination}";
            using var temp = new DirectoryFixture();
            var owner = new TestDispatcher();
            var clock = new FakeTimeProvider();
            var input = new FakeCapture(clock) { StopDelay = delayed ? TimeSpan.FromMilliseconds(100) : TimeSpan.Zero };
            var model = new FakeTranscription(clock) { Delay = TimeSpan.FromSeconds(1) };
            var board = new FakeClipboard();
            var keys = new FakeKeyboard();
            var front = new FakeForeground { ProcessId = 41 };
            var focus = new FakeFocus(FocusVerdict.InTarget);
            using var paste = new ClipboardPaster(board, keys, clock);
            var insertion = new InsertionCoordinator(paste, keys, focus, front, new FakeKeyboardState(), time: clock);
            using var coordinator = new DictationCoordinator(owner, new DictationCoordinatorDependencies(
                () => input, model, insertion, temp.Layout) { Time = clock, ContextProvider = () => front.Current });
            var bridge = new Bridge(binding, order, owner, coordinator);
            bridge.Hook.Hold(locked);
            owner.Pump();
            Assert.Equal(new DictationState.Recording(locked), coordinator.State);
            var folder = coordinator.ActiveSessionFolder!;
            var pcm = new byte[32_000];
            Array.Fill(pcm, (byte)7);
            File.WriteAllBytes(FileLayout.AudioPcm(folder), pcm);
            clock.Advance(TimeSpan.FromMilliseconds(1250));
            bridge.Leave(sleep);
            front.ProcessId = null;
            owner.Pump();
            Assert.Equal(1, input.StopCount);
            clock.Advance(TimeSpan.FromMilliseconds(200));
            owner.Pump();
            Assert.IsType<DictationState.Transcribing>(coordinator.State);
            Assert.Equal(1, model.Calls);
            Assert.Null(keys.Typed);
            bridge.Resume(sleep);
            front.ProcessId = destination;
            owner.Pump();
            Assert.Equal([false, true], bridge.Hook.Refreshes);
            clock.Advance(TimeSpan.FromSeconds(2));
            owner.Pump();
            Assert.True(coordinator.State.IsTerminal, trace);
            Assert.Equal(1, input.StopCount);
            Assert.Equal(1, model.Calls);
            Assert.Equal(pcm, File.ReadAllBytes(FileLayout.AudioPcm(folder)));
            var saved = SessionMetaFile.TryRead(folder)!;
            Assert.Equal("clean", saved.CleanedTranscript);
            if (keys.Typed is not null || keys.Pastes != 0 || board.CurrentText != "clean"
                || saved.Status != SessionStatus.CopiedToClipboard || model.SeenContext?.CopyOnly != true)
            {
                violations.Add($"{trace} typed={keys.Typed}, status={saved.Status}, copyOnly={model.SeenContext?.CopyOnly}");
            }
        }
        Assert.Equal(orders.Length * 168, count);
        Assert.True(violations.Count == 0,
            $"{violations.Count} of {count}, typed={violations.Count(v => v.Contains("typed=clean", StringComparison.Ordinal))}. "
            + string.Join(" | ", violations.Take(3)));
    }

    private sealed class DirectoryFixture : IDisposable
    {
        public FileLayout Layout { get; } = new(Directory.CreateTempSubdirectory("jot-lock-").FullName);
        public void Dispose() => Directory.Delete(Layout.Root, true);
    }
}
