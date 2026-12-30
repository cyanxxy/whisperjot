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

using System.Text;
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
using static Windows.Win32.UI.Input.KeyboardAndMouse.VIRTUAL_KEY;

public sealed class TypingTests
{
    // One instance per case. A single xUnit class serializes access to the
    // simulated endpoint. Every timing boundary is driven by virtual time.
    private sealed class Run : IDisposable
    {
        private readonly FakeTimeProvider _clock = new();
        private readonly TestDispatcher _owner = new();
        private readonly ClipboardPaster _paster;
        private readonly InsertionCoordinator _ladder;
        internal readonly FakeClipboard Board = new("original");
        internal readonly FakeForeground Front = new();
        internal readonly FakeFocus Focus = new(FocusVerdict.InTarget);
        internal readonly SendInputKeyboard Keyboard;
        internal readonly List<(int? Process, KEYBDINPUT[] Keys)> Batches = [];
        internal readonly HashSet<VIRTUAL_KEY> Held = [];
        internal readonly StringBuilder Text = new();
        internal Func<int, int, int> Count = (_, size) => size;
        internal Action<int>? Between;

        internal Run()
        {
            Keyboard = new SendInputKeyboard(_clock);
            _paster = new ClipboardPaster(Board, Keyboard, _clock);
            _ladder = new InsertionCoordinator(_paster, Keyboard, Focus, Front, new FakeKeyboardState(), time: _clock);
            Recorder.Capture = Record;
        }

        private int Record(KEYBDINPUT[] keys)
        {
            int accepted = Count(Batches.Count, keys.Length);
            Assert.InRange(accepted, 0, keys.Length);
            Batches.Add((Front.ProcessId, keys[..accepted]));
            foreach (var key in keys.AsSpan(0, accepted))
            {
                if (key.Unicode)
                {
                    if (!key.Up) { Text.Append((char)key.wScan); }
                    continue;
                }
                if (key.Up) { Held.Remove(key.wVk); continue; }
                Held.Add(key.wVk);
                if (key.wVk is VK_INSERT or VK_V) { Text.Append(Board.CurrentText); }
                if (key.wVk == VK_RETURN)
                {
                    Assert.Contains(VK_SHIFT, Held);
                    Text.Append('\n');
                }
            }
            return accepted;
        }

        internal Task<InsertionOutcome> InsertAsync(string text, CancellationToken token) =>
            DriveAsync(() => _ladder.InsertAsync(text, Front.Current, token), token);

        internal SessionMeta Dictate(string text, FileLayout layout)
        {
            var mic = new FakeCapture(_clock);
            var service = new FakeTranscription(_clock) { Result = new(text, text, "fixture") };
            using var coordinator = new DictationCoordinator(_owner, new DictationCoordinatorDependencies(
                () => mic, service, _ladder, layout) { Time = _clock, ContextProvider = () => Front.Current });
            _owner.Run(() => Assert.True(coordinator.Handle(HotkeyIntent.Begin)));
            _owner.Pump();
            var folder = coordinator.ActiveSessionFolder!;
            File.WriteAllBytes(FileLayout.AudioPcm(folder), new byte[32_000]);
            _owner.Run(() => Assert.True(coordinator.Handle(HotkeyIntent.Finalize)));
            _owner.Pump();
            // Hold the first batch fixed, then move focus in its virtual gap.
            Assert.Single(Batches);
            Front.ProcessId = 43;
            Front.ProcessName = "second";
            Focus.Verdict = FocusVerdict.Unknown;
            for (int step = 0; step < 100 && !coordinator.State.IsTerminal; step++)
            {
                _clock.Advance(TimeSpan.FromMilliseconds(5));
                _owner.Pump();
            }
            Assert.True(coordinator.State.IsTerminal);
            Assert.Equal(1, service.Calls);
            Assert.Equal(text, coordinator.LastResult);
            return SessionMetaFile.TryRead(folder)!;
        }

        internal async Task<T> DriveAsync<T>(Func<Task<T>> start, CancellationToken token)
        {
            Task<T>? task = null;
            _owner.Run(() => task = start());
            _owner.Pump();
            int last = 0;
            for (int i = 0; i < 500 && !task!.IsCompleted; i++)
            {
                token.ThrowIfCancellationRequested();
                if (Batches.Count > last)
                {
                    last = Batches.Count;
                    Between?.Invoke(last);
                }
                _clock.Advance(TimeSpan.FromMilliseconds(5));
                _owner.Pump();
            }
            Assert.True(task!.IsCompleted, "The virtual clock did not drain all batches");
            return await task.WaitAsync(token);
        }

        public void Dispose()
        {
            Recorder.Capture = null;
            _paster.Dispose();
        }
    }

    [Fact]
    public async Task Every_utf16_unit_and_each_newline_shape_round_trip()
    {
        var token = TestContext.Current.CancellationToken;
        // Every non-surrogate BMP scalar plus all 1,024 high and all 1,024
        // low surrogates, paired in a permutation. Never present invalid UTF-16.
        var text = new StringBuilder();
        for (int i = 0; i <= char.MaxValue; i++)
        {
            if (!char.IsSurrogate((char)i)) { text.Append((char)i); }
        }
        for (int i = 0; i < 1024; i++)
        {
            text.Append((char)(0xd800 + i)).Append((char)(0xdfff - i));
        }
        Assert.Equal(65536, text.Length);
        for (int i = 0; i < text.Length; i += 512)
        {
            await RoundTripAsync(text.ToString(i, 512), token);
        }
        foreach (var seam in new[] { "\r", "\n", "\r\n", "\r\r\n", "😀", "a\u0301", "👩‍💻" })
        for (int left = 0; left <= 65; left++)
        {
            await RoundTripAsync(new string('x', left) + seam + new string('y', 66 - left), token);
        }
    }

    private static async Task RoundTripAsync(string text, CancellationToken token)
    {
        using var run = new Run();
        int units = await run.DriveAsync(() => run.Keyboard.TypeTextAsync(text, static () => ValueTask.FromResult(true), token), token);
        Assert.Equal(text.Length, units);
        Assert.Equal(text.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n'), run.Text.ToString());
        Assert.Empty(run.Held);
        foreach (var (_, batch) in run.Batches)
        {
            Assert.InRange(batch.Length, 2, 132);
            for (int i = 0; i < batch.Length;)
            {
                var down = batch[i++];
                Assert.False(down.Up);
                if (down.Unicode)
                {
                    var up = batch[i++];
                    Assert.True(up.Unicode && up.Up && down.wScan == up.wScan);
                }
                else
                {
                    Assert.Equal(VK_SHIFT, down.wVk);
                    Assert.Equal(VK_RETURN, batch[i].wVk);
                    Assert.False(batch[i++].Up);
                    Assert.Equal(VK_RETURN, batch[i].wVk);
                    Assert.True(batch[i++].Up);
                    Assert.Equal(VK_SHIFT, batch[i].wVk);
                    Assert.True(batch[i++].Up);
                }
            }
        }
    }

    [Fact]
    public async Task A_rejected_whole_batch_is_retried_without_duplication()
    {
        var token = TestContext.Current.CancellationToken;
        for (int length = 1; length <= 200; length++)
        for (int fail = 0; fail < (length + 31) / 32; fail++)
        {
            using var run = new Run { Count = (i, n) => i == fail ? 0 : n };
            var input = Sample(length);
            Assert.Equal(InsertionOutcome.Inserted, await run.InsertAsync(input, token));
            Assert.Equal(input, run.Text.ToString());
            Assert.Empty(run.Held);
        }
    }

    private static string Sample(int length) =>
        new(Enumerable.Range(0, length).Select(i => (char)('a' + i % 23)).ToArray());

    [Fact]
    public void A_split_delivery_is_not_reported_as_inserted()
    {
        var violations = new List<string>();
        var root = Directory.CreateTempSubdirectory("jot-delivery-");
        try
        {
            foreach (int length in new[] { 33, 200, 201 })
            {
                using var run = new Run();
                run.Board.Locked = length > 200;
                var input = Sample(length);
                var saved = run.Dictate(input, new FileLayout(root.FullName));
                Assert.Equal(input, saved.CleanedTranscript);
                Assert.Equal(42, run.Batches[0].Process);
                int other = run.Batches.Where(b => b.Process == 43).Sum(b => b.Keys.Count(k => k.Unicode && !k.Up));
                if (other > 0 && saved.Status == SessionStatus.Inserted)
                {
                    violations.Add($"length={length}, in second window={other}, saved status={saved.Status}");
                }
            }
        }
        finally
        {
            root.Delete(true);
        }
        Assert.True(violations.Count == 0, string.Join(" | ", violations));
    }

    [Fact]
    public async Task An_accepted_prefix_is_not_inserted_twice()
    {
        var token = TestContext.Current.CancellationToken;
        var failures = new List<string>();
        var input = Sample(65);
        for (int batch = 0; batch <= 1; batch++)
        for (int units = 1; units < 32; units++)
        {
            using var run = new Run { Count = (i, n) => i == batch ? units * 2 : n };
            var result = await run.InsertAsync(input, token);
            var observed = run.Text.ToString();
            if (observed != input)
            {
                int start = batch * 32;
                Assert.Equal(input[..(start + units)] + input[start..], observed);
                failures.Add($"batch={batch}, prefix={units}, length={observed.Length}, status={result}");
            }
        }
        Assert.True(failures.Count == 0, $"{failures.Count} of 62. " + string.Join(" | ", failures.Take(2)));
    }

    [Fact]
    public async Task A_transcript_does_not_span_two_foreground_processes()
    {
        var token = TestContext.Current.CancellationToken;
        var violations = new List<string>();
        int cases = 0;
        for (int count = 1; count <= 7; count++)
        for (int mask = 0; mask < (1 << (count - 1)); mask++)
        {
            cases++;
            using var run = new Run();
            int original = run.Front.ProcessId!.Value;
            run.Between = sent =>
            {
                run.Front.ProcessId = original + ((mask >> (sent - 1)) & 1);
            };
            var input = Sample(32 * (count - 1) + 1);
            var status = await run.InsertAsync(input, token);
            var recipients = run.Batches.Select(batch => batch.Process).Distinct().ToList();
            var inspected = run.Focus.Inspected.Select(context => context.TargetProcessId).Distinct().ToList();
            if (recipients.Count > 1 || recipients.Except(inspected).Any())
            {
                violations.Add($"batches={count}, mask={mask}, checked={string.Join(',', inspected)}, recipients={string.Join(',', recipients)}, result={status}");
            }
            else if (mask == 0)
            {
                Assert.Equal(input, run.Text.ToString());
                Assert.Equal(InsertionOutcome.Inserted, status);
            }
        }
        Assert.Equal(127, cases);
        Assert.True(violations.Count == 0, $"{violations.Count} of {cases}. " + string.Join(" | ", violations.Take(2)));
    }

    [Fact]
    public async Task Paste_only_targets_remain_paste_only_when_the_clipboard_is_unavailable()
    {
        var token = TestContext.Current.CancellationToken;
        var failures = new List<string>();
        int cases = 0;
        foreach (string process in AppQuirks.Terminals.Keys.Concat(AppQuirks.PasteOnly))
        foreach (string text in new[] { "words", "first\nsecond", Sample(201) })
        foreach (bool busy in new[] { false, true })
        {
            cases++;
            using var run = new Run();
            run.Front.ProcessName = process;
            run.Board.Locked = busy;
            var status = await run.InsertAsync(text, token);
            if (run.Batches.Any(batch => batch.Keys.Any(key => key.Unicode)))
            {
                failures.Add($"{process} length={text.Length}, busy={busy}, result={status}");
            }
            else if (!busy)
            {
                Assert.Equal(InsertionOutcome.Inserted, status);
                Assert.Equal(text, run.Text.ToString());
                Assert.Empty(run.Held);
            }
        }
        Assert.Equal(84, cases);
        Assert.True(failures.Count == 0, $"{failures.Count} of {cases}. " + string.Join(" | ", failures.Take(3)));
    }

    [Fact]
    public async Task A_short_paste_press_does_not_leave_modifiers_held()
    {
        var token = TestContext.Current.CancellationToken;
        var failures = new List<string>();
        foreach (var chord in Enum.GetValues<PasteChord>())
        {
            VIRTUAL_KEY[] expected = chord switch
            {
                PasteChord.CtrlV => [VK_CONTROL, VK_V],
                PasteChord.CtrlShiftV => [VK_CONTROL, VK_SHIFT, VK_V],
                PasteChord.ShiftInsert => [VK_SHIFT, VK_INSERT],
                _ => throw new InvalidOperationException(),
            };
            int length = expected.Length;
            for (int accepted = 0; accepted <= length; accepted++)
            {
                using var run = new Run { Count = (i, n) => i == 0 ? accepted : n };
                bool pasted = await run.DriveAsync(() => run.Keyboard.PressPasteAsync(chord, token), token);
                Assert.Equal(accepted == length, pasted);
                Assert.Equal(expected.Take(accepted), run.Batches[0].Keys.Select(k => k.wVk));
                Assert.All(run.Batches[0].Keys, k =>
                {
                    Assert.False(k.Up);
                    Assert.Equal(k.wVk == VK_INSERT, k.dwFlags.HasFlag(KEYBD_EVENT_FLAGS.KEYEVENTF_EXTENDEDKEY));
                });
                if (pasted)
                {
                    Assert.Equal(expected.Reverse(), run.Batches[1].Keys.Select(k => k.wVk));
                    Assert.All(run.Batches[1].Keys, k => Assert.True(k.Up));
                }
                if (run.Held.Count > 0) { failures.Add($"{chord}, accepted={accepted}, held={string.Join(',', run.Held)}"); }
            }
            for (int accepted = 0; accepted < length; accepted++)
            {
                using var run = new Run { Count = (i, n) => i == 1 ? accepted : n };
                Assert.True(await run.DriveAsync(() => run.Keyboard.PressPasteAsync(chord, token), token));
                Assert.Equal("original", run.Text.ToString());
                Assert.Equal(expected.Reverse(), run.Batches[^1].Keys.Select(k => k.wVk));
                Assert.Empty(run.Held);
            }
        }
        Assert.True(failures.Count == 0, string.Join(" | ", failures));
    }

    [Fact]
    public async Task A_partial_batch_finishes_the_scalar_before_returning_a_suffix()
    {
        const string sample = "a😀b";
        var token = TestContext.Current.CancellationToken;
        for (int accepted = 3; accepted <= 5; accepted++)
        {
            using var run = new Run { Count = (i, n) => i == 0 ? accepted : n };
            var count = await run.Keyboard.TypeTextAsync(sample, static () => ValueTask.FromResult(true), token);
            Assert.Equal(3, count);
            Assert.Equal("a😀", run.Text.ToString());
            Assert.Equal(6, run.Batches.Sum(batch => batch.Keys.Length));
        }
    }

    [Fact]
    public async Task A_partial_release_is_retried_after_a_short_press_or_newline()
    {
        var token = TestContext.Current.CancellationToken;
        using var run = new Run { Count = (i, n) => i == 0 ? 2 : i == 1 ? 1 : n };
        Assert.False(await run.Keyboard.PressPasteAsync(PasteChord.CtrlShiftV, token));
        Assert.Empty(run.Held);
        run.Batches.Clear();
        Assert.Equal(2, await run.Keyboard.TypeTextAsync("\r\nx", static () => ValueTask.FromResult(true), token));
        Assert.Equal("\n", run.Text.ToString());
        Assert.Empty(run.Held);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Focus_is_rechecked_inside_the_same_window_between_batches(bool password)
    {
        using var run = new Run();
        run.Between = _ =>
        {
            if (password) { run.Focus.Verdict = FocusVerdict.SecureField; }
            else { run.Keyboard.FocusedWindowId = 123; }
        };
        var text = Sample(33);
        var outcome = await run.InsertAsync(text, TestContext.Current.CancellationToken);
        Assert.Equal(password ? InsertionOutcome.BlockedSecureField : InsertionOutcome.FrontmostChanged, outcome);
        Assert.Equal(text[..32], run.Text.ToString());
        Assert.Equal("original", run.Board.CurrentText);
    }
}
