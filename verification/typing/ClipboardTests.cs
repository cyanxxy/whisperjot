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
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;
using WhisperJot.Core.Tests.Insertion;

public sealed class ClipboardTests
{
    // One writer per open, as in OpenClipboard. Simulate delayed rendering
    // inside a read and competing clients immediately after CloseClipboard.
    private sealed class Board : IClipboard
    {
        private const uint TextFormat = 13, s_markerFormat = 14, s_excludeFromMonitors = 15,
            s_allowHistory = 16, s_allowCloud = 17;
        private readonly Dictionary<uint, byte[]> _formats = new() { [TextFormat] = "original"u8.ToArray() };
        private uint Revision { get; set; } = 1;
        public bool RenderOnRead, Locked, RefuseText, CorruptText;
        public Action<int>? Closed;
        public int Opens;
        public string? Text => ReadString(TextFormat);

        internal readonly FakeTimeProvider Clock = new();
        private TimeProvider _time => Clock;
        private readonly ILogger _log = NullLogger.Instance;
        private readonly Queue<Action> _work = new();
        internal bool Pause, IsOpen;
        internal Action? DuringEmpty;
        internal int EnumerationError { get; set; }
        internal bool Unreadable { get; set; }
        internal string? Marker => ReadString(s_markerFormat);

        private static class Log
        {
            public static void RollbackFailed(ILogger log) => throw new InvalidOperationException("Rollback failed");
            public static void LateFailure(ILogger log, Exception exception) => throw new InvalidOperationException("Owner failed", exception);
            public static void OwnerNotAnswering(ILogger log, double seconds) => Assert.Equal(2, seconds);
        }

        private void Dispatch()
        {
            if (!Pause) { Resume(); }
        }

        internal void Resume() => _work.Dequeue()();

        private bool Open()
        {
            Assert.False(IsOpen);
            IsOpen = !Locked;
            return IsOpen;
        }

        private void Close()
        {
            Assert.True(IsOpen);
            IsOpen = false;
            Opens++;
            Closed?.Invoke(Opens);
        }

        private uint NextFormat(uint after) => _formats.Keys.Where(k => k > after).Order().FirstOrDefault();
        private static bool IsMemoryFormat(uint format) => true;
        private byte[]? ReadBytes(uint format)
        {
            if (RenderOnRead) { Revision++; }
            return Unreadable ? null : _formats[format];
        }

        private string? ReadString(uint format) =>
            _formats.TryGetValue(format, out var bytes) ? Encoding.UTF8.GetString(bytes) : null;

        private bool Clear()
        {
            var hook = DuringEmpty;
            DuringEmpty = null;
            hook?.Invoke();
            Revision++;
            _formats.Clear();
            return true;
        }

        private bool SetBytes(uint format, ReadOnlySpan<byte> data)
        {
            Revision++;
            _formats[format] = data.ToArray();
            return true;
        }

        private bool SetString(uint format, string value) =>
            !(RefuseText && format == TextFormat)
            && SetBytes(format, Encoding.UTF8.GetBytes(CorruptText && format == TextFormat ? "wrong" : value));

        public void Copy()
        {
            Clear();
            SetString(TextFormat, "other");
        }

        /* clipboard methods */
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public async Task Revisions_belong_to_the_successful_open(bool render, bool lockAfterWrite)
    {
        var time = new FakeTimeProvider();
        var board = new Board { RenderOnRead = render };
        board.Closed = n => board.Locked = n == 2 && lockAfterWrite;
        var keys = new FakeKeyboard();
        using var paste = new ClipboardPaster(board, keys, time);
        Assert.True(await paste.PasteAsync("words", PasteChord.CtrlV, TestContext.Current.CancellationToken));
        Assert.Equal(1, keys.Pastes);
        Assert.Equal("words", board.Text);
        board.Locked = false;
        time.Advance(ClipboardPaster.RestoreDelay);
        await paste.RestoreTask;
        Assert.Equal("original", board.Text);
    }

    [Theory]
    [InlineData(true, true)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(false, false)]
    public async Task A_busy_first_open_must_still_match_the_initial_revision(bool copyOnly, bool competingCopy)
    {
        var board = new Board { Locked = true, RenderOnRead = true };
        var keys = new FakeKeyboard();
        using var paste = new ClipboardPaster(board, keys, board.Clock);
        var front = new FakeForeground();
        var ladder = new InsertionCoordinator(paste, keys, new FakeFocus(FocusVerdict.InTarget), front,
            new FakeKeyboardState(), time: board.Clock);
        var token = TestContext.Current.CancellationToken;
        const string words = "two\nlines";
        var delivery = ladder.InsertAsync(words, front.Current with { CopyOnly = copyOnly }, token);
        Assert.False(delivery.IsCompleted);
        Assert.Equal(0, board.Opens);
        if (competingCopy) { board.Copy(); }
        board.Locked = false;
        board.Clock.Advance(TimeSpan.FromMilliseconds(10));
        var success = copyOnly ? InsertionOutcome.FellBackToClipboard : InsertionOutcome.Inserted;
        Assert.Equal(competingCopy ? InsertionOutcome.FrontmostChanged : success, await delivery.WaitAsync(token));
        Assert.Equal(competingCopy ? 1 : 2, board.Opens);
        Assert.Equal(competingCopy ? "other" : words, board.Text);
        Assert.Equal(competingCopy || copyOnly ? 0 : 1, keys.Pastes);
        Assert.Null(keys.Typed);
    }

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public async Task A_new_copy_after_read_or_write_wins(int step)
    {
        var board = new Board();
        board.Closed = n => { if (n == step) { board.Copy(); } };
        var keys = new FakeKeyboard();
        using var paste = new ClipboardPaster(board, keys, new FakeTimeProvider());
        Assert.False(await paste.PasteAsync("words", PasteChord.CtrlV, TestContext.Current.CancellationToken));
        Assert.Equal(0, keys.Pastes);
        Assert.Equal("other", board.Text);
    }

    [Fact]
    public async Task Refusal_after_clear_restores_snapshot_and_allows_typing()
    {
        var time = new FakeTimeProvider();
        var board = new Board { RefuseText = true };
        var front = new FakeForeground();
        var keys = new FakeKeyboard();
        using var paste = new ClipboardPaster(board, keys, time);
        var ladder = new InsertionCoordinator(paste, keys, new FakeFocus(FocusVerdict.InTarget), front,
            new FakeKeyboardState(), time: time);
        const string words = "two\nlines";
        await ladder.InsertAsync(words, front.Current, TestContext.Current.CancellationToken);
        Assert.Equal("original", board.Text);
        Assert.Equal(0, keys.Pastes);
        Assert.Equal(words, keys.Typed);
    }

    [Fact]
    public async Task Refused_permanent_copy_rolls_back_even_after_a_transient_paste()
    {
        foreach (var pending in new[] { false, true })
        {
            var board = new Board();
            using var paste = new ClipboardPaster(board, new FakeKeyboard(), board.Clock);
            var token = TestContext.Current.CancellationToken;
            if (pending) { Assert.True(await paste.PasteAsync("first", PasteChord.CtrlV, token)); }
            board.RefuseText = true;
            Assert.False(await paste.CopyOnlyAsync("second", token));
            Assert.Equal("original", board.Text);
            Assert.Null(board.Marker);
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Incomplete_snapshots_never_allow_a_destructive_copy(bool unreadable)
    {
        var board = new Board { Unreadable = unreadable, EnumerationError = unreadable ? 0 : 5 };
        using var paste = new ClipboardPaster(board, new FakeKeyboard(), board.Clock);
        Assert.False(await paste.CopyOnlyAsync("words", TestContext.Current.CancellationToken));
        Assert.Equal("original", board.Text);
        Assert.Equal(1, board.Opens);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public async Task Abandoning_a_write_during_empty_rolls_back_before_close(bool copy, bool cancel)
    {
        var token = TestContext.Current.CancellationToken;
        using var stop = CancellationTokenSource.CreateLinkedTokenSource(token);
        var board = new Board();
        var keys = new FakeKeyboard();
        using var paste = new ClipboardPaster(board, keys, board.Clock);
        var front = new FakeForeground();
        var ladder = new InsertionCoordinator(paste, keys, new FakeFocus(FocusVerdict.InTarget), front,
            new FakeKeyboardState(), time: board.Clock);
        const string words = "two\nlines";
        board.Closed = n => board.Pause = n == 1;
        using var resume = new ManualResetEventSlim();
        var blocked = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        board.DuringEmpty = () =>
        {
            blocked.SetResult();
            resume.Wait(token);
        };
        var task = ladder.InsertAsync(words, front.Current with { CopyOnly = copy }, stop.Token);
        var owner = Task.Run(board.Resume, token);
        try
        {
            await blocked.Task.WaitAsync(token);
            if (cancel)
            {
                stop.Cancel();
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => task.WaitAsync(token));
            }
            else
            {
                board.Clock.Advance(TimeSpan.FromSeconds(2));
                Assert.Equal(copy ? InsertionOutcome.FrontmostChanged : InsertionOutcome.Inserted, await task.WaitAsync(token));
            }
            Assert.True(board.IsOpen);
            Assert.Equal(0, keys.Pastes);
            Assert.Equal(copy || cancel ? null : words, keys.Typed);
        }
        finally
        {
            resume.Set();
            await owner;
        }
        Assert.False(board.IsOpen);
        Assert.Null(board.Marker);
        Assert.Equal("original", board.Text);
    }

    [Fact]
    public async Task A_deadline_during_close_cannot_abandon_an_already_committed_write()
    {
        var board = new Board();
        board.Closed = n => { if (n == 2) { board.Clock.Advance(TimeSpan.FromSeconds(2)); } };
        using var paste = new ClipboardPaster(board, new FakeKeyboard(), board.Clock);
        Assert.True(await paste.PasteAsync("words", PasteChord.CtrlV, TestContext.Current.CancellationToken));
        Assert.Equal("words", board.Text);
        board.Clock.Advance(ClipboardPaster.RestoreDelay);
        await paste.RestoreTask;
        Assert.Equal("original", board.Text);
    }

    [Fact]
    public async Task A_copy_receipt_requires_verified_text_and_an_unchanged_revision()
    {
        var token = TestContext.Current.CancellationToken;
        foreach (var corrupt in new[] { false, true })
        {
            var board = new Board { CorruptText = corrupt };
            if (!corrupt) { board.Closed = n => { if (n == 2) { board.Copy(); } }; }
            using var paste = new ClipboardPaster(board, new FakeKeyboard(), board.Clock);
            Assert.False(await paste.CopyOnlyAsync("words", token));
            Assert.Equal(corrupt ? "original" : "other", board.Text);
        }
    }

    [Fact]
    public async Task A_timed_out_write_still_in_the_queue_never_opens()
    {
        var board = new Board();
        board.Closed = n => board.Pause = n == 1;
        using var paste = new ClipboardPaster(board, new FakeKeyboard(), board.Clock);
        var task = paste.CopyOnlyAsync("words", TestContext.Current.CancellationToken);
        board.Clock.Advance(TimeSpan.FromSeconds(2));
        Assert.False(await task);
        board.Resume();
        Assert.Equal(1, board.Opens);
        Assert.Equal("original", board.Text);
    }
}
