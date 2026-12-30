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
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Tests.Transcription;

namespace WhisperJot.Core.Tests.Insertion;

public sealed class ClipboardVerificationTests
{
    [Fact]
    public async Task Only_unmarked_snapshots_survive_two_pastes()
    {
        var token = TestContext.Current.CancellationToken;
        for (var mask = 0; mask < 16; mask++)
        {
            var time = new FakeTimeProvider();
            var board = new FakeClipboard();
            var formats = new List<ClipboardFormatData>();
            for (var i = 0; i < 3; i++)
            {
                if ((mask & (1 << i)) != 0)
                {
                    formats.Add(new ClipboardFormatData((uint)(13 + i), new byte[] { 0, (byte)i, 255 }));
                }
            }
            var marked = (mask & 8) != 0;
            board.Replace(new ClipboardContents(formats, marked ? "previous" : null));
            using var paster = new ClipboardPaster(board, new FakeKeyboard(), time);
            Assert.True(await paster.PasteAsync("A", PasteChord.CtrlV, token));
            Assert.True(await paster.PasteAsync("B", PasteChord.CtrlV, token));
            time.Advance(ClipboardPaster.RestoreDelay);
            await paster.RestoreTask;
            var restored = await board.ReadIfCurrentAsync(board.SequenceNumber, token);
            Assert.NotNull(restored);
            Assert.Null(restored.SessionMarker);
            Assert.Equal(marked ? 0 : formats.Count, restored.Formats.Count);
            foreach (var (before, after) in formats.Zip(restored.Formats))
            {
                Assert.Equal(before.Format, after.Format);
                Assert.True(before.Data.Span.SequenceEqual(after.Data.Span));
            }
        }
    }

    [Fact(Explicit = true)]
    public async Task Every_serial_ownership_transition()
    {
        var token = TestContext.Current.CancellationToken;
        var traces = Environment.GetEnvironmentVariable("JOT_CLIPBOARD_CASES");
        Assert.NotNull(traces);
        var cases = traces.Split('\n').Where(line => line.StartsWith("win ", StringComparison.Ordinal)).ToArray();
        Assert.Equal(350, cases.Length);
        foreach (var line in cases)
        {
            var columns = line.Split(' ');
            Assert.Equal(3, columns.Length);
            Assert.Equal(columns[1].Length, columns[2].Length);
            var time = new FakeTimeProvider();
            var board = new FakeClipboard("X");
            using var paster = new ClipboardPaster(board, new FakeKeyboard(), time);
            foreach (var (action, expected) in columns[1].Zip(columns[2]))
            {
                board.WritesRefused = action is 'F' or 'G';
                switch (action)
                {
                    case 'A' or 'B' or 'F':
                        Assert.Equal(action != 'F', await paster.PasteAsync(action.ToString(), PasteChord.CtrlV, token));
                        break;
                    case 'X' or 'Y' or 'a':
                        board.UserCopies(char.ToUpperInvariant(action).ToString());
                        break;
                    case '-':
                        board.Replace(ClipboardContents.Empty);
                        break;
                    case 'K' or 'G':
                        Assert.Equal(action != 'G', await paster.CopyOnlyAsync("K", token));
                        break;
                    case 'R':
                        time.Advance(ClipboardPaster.RestoreDelay);
                        await paster.RestoreTask;
                        break;
                    default:
                        throw new InvalidDataException(line);
                }
                var content = await board.ReadIfCurrentAsync(board.SequenceNumber, token);
                var marked = content?.SessionMarker is not null;
                var text = expected == '-' ? null : char.ToUpperInvariant(expected).ToString();
                Assert.True(marked == (expected is 'A' or 'B') && board.CurrentText == text,
                    $"{line} after {action}, expected {expected}, got {board.CurrentText}, marked {marked}");
            }
        }
    }

    // Win32Clipboard opens for each call separately. OpenClipboard excludes
    // other writers only until CloseClipboard (Microsoft Learn, 2026-12-26).
    private sealed class Board(FakeTimeProvider time) : IClipboard, IKeyboardOutput
    {
        internal FakeClipboard Contents { get; } = new("original");
        internal bool CopyBeforeOpen { get; init; }
        internal bool RenderOnRead { get; init; }
        internal bool CopyAfterRead { get; init; }
        internal bool CopyAfterWrite { get; init; }
        internal bool LockAfterWrite { get; init; }
        internal bool DelayFirstRestore { get; init; }
        internal bool RefuseFirstRestore { get; init; }
        internal TaskCompletionSource<bool>? FirstPress { get; init; }
        internal TaskCompletionSource<bool> Waiting { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal List<string?> AtKeyDown { get; } = [];
        public uint SequenceNumber => Contents.SequenceNumber;

        public async Task<ClipboardContents?> ReadIfCurrentAsync(uint expected, CancellationToken cancellationToken)
        {
            if (CopyBeforeOpen)
            {
                Contents.UserCopies("new copy");
            }
            if (expected != SequenceNumber)
            {
                return null;
            }
            if (RenderOnRead)
            {
                Contents.UserCopies("rendered");
            }
            var result = await Contents.ReadIfCurrentAsync(SequenceNumber, cancellationToken);
            if (CopyAfterRead)
            {
                Contents.UserCopies("new copy");
            }
            return result;
        }

        public async Task<ClipboardWrite?> WriteIfCurrentAsync(string text, string? marker, uint expected,
            ClipboardContents snapshot, CancellationToken cancellationToken)
        {
            var written = await Contents.WriteIfCurrentAsync(text, marker, expected, snapshot, cancellationToken);
            if (LockAfterWrite)
            {
                Contents.Locked = true;
            }
            if (CopyAfterWrite)
            {
                Contents.UserCopies("new copy");
            }
            return written;
        }

        public async Task<bool> RestoreAsync(ClipboardContents contents, uint sequence, string marker, CancellationToken cancellationToken)
        {
            if (RefuseFirstRestore && Waiting.TrySetResult(true))
            {
                return false;
            }
            // Model a failed first OpenClipboard and its cancellable retry
            // gap. The next open succeeds. No system clipboard is involved.
            if (DelayFirstRestore && Waiting.TrySetResult(true))
            {
                await Task.Delay(TimeSpan.FromMilliseconds(10), time, cancellationToken);
            }
            return await Contents.RestoreAsync(contents, sequence, marker, cancellationToken);
        }

        public Task<bool> PressPasteAsync(PasteChord chord, CancellationToken cancellationToken)
        {
            AtKeyDown.Add(Contents.CurrentText);
            return AtKeyDown.Count == 1 && FirstPress is not null ? FirstPress.Task : Task.FromResult(true);
        }

        public Task<int> TypeTextAsync(string text, Func<ValueTask<bool>> stillTarget, CancellationToken cancellationToken) =>
            throw new InvalidOperationException("The paste layer must not type");
    }

    [Fact]
    public async Task Second_paste_during_a_restore_retry_preserves_original_contents()
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { DelayFirstRestore = true };
        using var paster = new ClipboardPaster(board, board, time);
        var token = TestContext.Current.CancellationToken;
        Assert.True(await paster.PasteAsync("A", PasteChord.CtrlV, token));
        var firstRestore = paster.RestoreTask;
        time.Advance(ClipboardPaster.RestoreDelay);
        Assert.Same(board.Waiting.Task, await Task.WhenAny(board.Waiting.Task, firstRestore));
        Assert.Equal("A", board.Contents.CurrentText);
        var second = paster.PasteAsync("B", PasteChord.CtrlV, token);
        Assert.True(await Clock.DriveAsync(second, time, TimeSpan.FromMilliseconds(10)));
        time.Advance(ClipboardPaster.RestoreDelay);
        await Task.WhenAll(firstRestore, paster.RestoreTask);
        Assert.Equal(["A", "B"], board.AtKeyDown);
        Assert.Equal("original", board.Contents.CurrentText);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_new_copy_before_the_snapshot_open_stops_delivery(bool copyOnly)
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { CopyBeforeOpen = true };
        using var paster = new ClipboardPaster(board, board, time);
        var token = TestContext.Current.CancellationToken;
        var delivered = copyOnly
            ? await paster.CopyOnlyAsync("A", token)
            : await paster.PasteAsync("A", PasteChord.CtrlV, token);
        Assert.False(delivered);
        Assert.Empty(board.AtKeyDown);
        Assert.Equal("new copy", board.Contents.CurrentText);
    }

    [Fact]
    public async Task Copy_between_snapshot_and_transcript_write_is_not_lost()
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { CopyAfterRead = true };
        using var paster = new ClipboardPaster(board, board, time);
        await paster.PasteAsync("A", PasteChord.CtrlV, TestContext.Current.CancellationToken);
        time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Equal("new copy", board.Contents.CurrentText);
    }

    [Fact]
    public async Task Rendering_a_delayed_format_during_snapshot_is_not_a_competing_copy()
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { RenderOnRead = true };
        using var paster = new ClipboardPaster(board, board, time);
        Assert.True(await paster.PasteAsync("A", PasteChord.CtrlV, TestContext.Current.CancellationToken));
        time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Equal(["A"], board.AtKeyDown);
        Assert.Equal("rendered", board.Contents.CurrentText);
    }

    [Fact]
    public async Task A_reader_opening_after_the_write_does_not_cost_the_original_clipboard()
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { LockAfterWrite = true };
        using var paster = new ClipboardPaster(board, board, time);
        Assert.True(await paster.PasteAsync("A", PasteChord.CtrlV, TestContext.Current.CancellationToken));
        board.Contents.Locked = false;
        time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Equal(["A"], board.AtKeyDown);
        Assert.Equal("original", board.Contents.CurrentText);
    }

    [Fact]
    public async Task Paste_key_is_only_pressed_for_the_transcript()
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { CopyAfterWrite = true };
        using var paster = new ClipboardPaster(board, board, time);
        await paster.PasteAsync("A", PasteChord.CtrlV, TestContext.Current.CancellationToken);
        time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Equal("new copy", board.Contents.CurrentText);
        Assert.Empty(board.AtKeyDown);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Refusing_an_entire_restore_attempt_keeps_the_snapshot(bool pasteAgain)
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { RefuseFirstRestore = true };
        using var paster = new ClipboardPaster(board, board, time);
        var token = TestContext.Current.CancellationToken;
        Assert.True(await paster.PasteAsync("A", PasteChord.CtrlV, token));
        time.Advance(ClipboardPaster.RestoreDelay);
        await board.Waiting.Task.WaitAsync(token);
        if (pasteAgain)
        {
            Assert.True(await paster.PasteAsync("B", PasteChord.CtrlV, token));
        }
        time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask.WaitAsync(token);
        Assert.Equal("original", board.Contents.CurrentText);
        Assert.Equal(1, board.Contents.Restores);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_late_press_completion_cannot_replace_the_newer_pastes_restore(bool accepted)
    {
        var time = new FakeTimeProvider();
        var board = new Board(time) { FirstPress = new(TaskCreationOptions.RunContinuationsAsynchronously) };
        using var paster = new ClipboardPaster(board, board, time);
        var token = TestContext.Current.CancellationToken;
        var first = paster.PasteAsync("A", PasteChord.CtrlV, token);
        Assert.False(first.IsCompleted);
        Assert.True(await paster.PasteAsync("B", PasteChord.CtrlV, token));
        var restore = paster.RestoreTask;
        board.FirstPress.SetResult(accepted);
        Assert.Equal(accepted, await first);
        Assert.Same(restore, paster.RestoreTask);
        time.Advance(ClipboardPaster.RestoreDelay);
        await restore;
        Assert.Equal(["A", "B"], board.AtKeyDown);
        Assert.Equal("original", board.Contents.CurrentText);
    }
}
