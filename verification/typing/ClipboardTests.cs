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
using WhisperJot.Core.Insertion;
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
        public bool RenderOnRead, Locked, RefuseText;
        public Action<int>? Closed;
        public int Opens;
        public string? Text => ReadString(TextFormat);

        private Task<T> WithClipboardAsync<T>(Func<T> body, T whenLocked, CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (Locked) { return Task.FromResult(whenLocked); }
            var value = body();
            Closed?.Invoke(++Opens);
            return Task.FromResult(value);
        }

        private uint NextFormat(uint after) => _formats.Keys.Where(k => k > after).Order().FirstOrDefault();
        private static bool IsMemoryFormat(uint format) => true;
        private byte[] ReadBytes(uint format)
        {
            if (RenderOnRead) { Revision++; }
            return _formats[format];
        }

        private string? ReadString(uint format) =>
            _formats.TryGetValue(format, out var bytes) ? Encoding.UTF8.GetString(bytes) : null;

        private bool Clear()
        {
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
            !(RefuseText && format == TextFormat) && SetBytes(format, Encoding.UTF8.GetBytes(value));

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
}
