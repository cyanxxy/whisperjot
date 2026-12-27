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

namespace WhisperJot.Core.Tests.Insertion;

public sealed class RestoreRaceTests
{
    private sealed class RacingClipboard : IClipboard
    {
        internal FakeClipboard Board { get; } = new();
        public uint SequenceNumber => Board.SequenceNumber;
        public Task<ClipboardContents?> ReadAsync(CancellationToken cancellationToken = default) =>
            Board.ReadAsync(cancellationToken);
        public Task<bool> WriteTextAsync(string text, string? sessionMarker, CancellationToken cancellationToken = default) =>
            Board.WriteTextAsync(text, sessionMarker, cancellationToken);
        public Task<ClipboardWrite?> WriteIfCurrentAsync(string text, string marker, uint expected,
            ClipboardContents snapshot, CancellationToken cancellationToken) =>
            Board.WriteIfCurrentAsync(text, marker, expected, snapshot, cancellationToken);
        public Task<bool> RestoreAsync(ClipboardContents contents, uint sequence, string marker, CancellationToken cancellationToken = default)
        {
            // Another process writes after ReadOpen closes, before RestoreOpen acquires.
            Board.UserCopies("new copy");
            return Board.RestoreAsync(contents, sequence, marker, cancellationToken);
        }
    }

    [Fact]
    public async Task CopyBeforeRestoreOpenWins()
    {
        var time = new FakeTimeProvider();
        var clipboard = new RacingClipboard();
        using var paster = new ClipboardPaster(clipboard, new FakeKeyboard(), time);
        Assert.True(await paster.PasteAsync("words", PasteChord.CtrlV, CancellationToken.None));
        time.Advance(ClipboardPaster.RestoreDelay);
        await paster.RestoreTask;
        Assert.Equal("new copy", clipboard.Board.CurrentText);
    }
}
