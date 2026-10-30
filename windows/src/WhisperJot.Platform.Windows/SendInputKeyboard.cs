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

using Windows.Win32.UI.Input.KeyboardAndMouse;
using WhisperJot.Core.Insertion;

namespace WhisperJot.Platform.Windows;

/// <summary>Keystrokes through <c>SendInput</c>, tagged so the app's own hook ignores them.</summary>
public sealed class SendInputKeyboard : IKeyboardOutput
{
    /// <summary>Characters per batch: Chromium-based apps drop input that arrives as one huge burst.</summary>
    private const int ChunkCharacters = 32;

    private static readonly TimeSpan ChunkGap = TimeSpan.FromMilliseconds(5);

    /// <summary>A zero gap between a synthetic press and release is deduplicated by some apps.</summary>
    private static readonly TimeSpan PasteKeyGap = TimeSpan.FromMilliseconds(10);

    private readonly TimeProvider _time;

    /// <summary>Creates the keyboard.</summary>
    public SendInputKeyboard(TimeProvider time)
    {
        _time = time;
    }

    /// <inheritdoc/>
    public async Task<int> TypeTextAsync(string text, CancellationToken cancellationToken)
    {
        var start = 0;
        while (start < text.Length)
        {
            var end = Math.Min(start + ChunkCharacters, text.Length);
            // Never split a surrogate pair across batches.
            if (end < text.Length && char.IsHighSurrogate(text[end - 1]))
            {
                end++;
            }
            if (!SyntheticInput.Send(UnicodeInputs(text.AsSpan(start, end - start))))
            {
                return start; // the batches before this one are already in the app
            }
            start = end;
            if (start < text.Length)
            {
                await Task.Delay(ChunkGap, _time, cancellationToken);
            }
        }
        return text.Length;
    }

    /// <inheritdoc/>
    public async Task<bool> PressPasteAsync(CancellationToken cancellationToken)
    {
        if (!SyntheticInput.Send(
            [
                SyntheticInput.Key(VIRTUAL_KEY.VK_CONTROL, up: false),
                SyntheticInput.Key(VIRTUAL_KEY.VK_V, up: false),
            ]))
        {
            return false;
        }
        await Task.Delay(PasteKeyGap, _time, CancellationToken.None); // the releases must always follow
        INPUT[] releases =
        [
            SyntheticInput.Key(VIRTUAL_KEY.VK_V, up: true),
            SyntheticInput.Key(VIRTUAL_KEY.VK_CONTROL, up: true),
        ];
        if (!SyntheticInput.Send(releases))
        {
            // Ctrl+V is already delivered, so this is not a failed paste — but a
            // Ctrl left down turns what the user types next into shortcuts, so
            // the release is worth one more try.
            await Task.Delay(PasteKeyGap, _time, CancellationToken.None);
            _ = SyntheticInput.Send(releases);
        }
        return true;
    }

    private static INPUT[] UnicodeInputs(ReadOnlySpan<char> text)
    {
        var inputs = new List<INPUT>(text.Length * 2);
        for (var i = 0; i < text.Length; i++)
        {
            var unit = text[i];
            if (unit == '\r' && i + 1 < text.Length && text[i + 1] == '\n')
            {
                continue; // CRLF is one line break
            }
            if (unit is '\n' or '\r')
            {
                // A typed Enter sends the message in chat apps; Shift+Enter is a new line everywhere.
                inputs.Add(SyntheticInput.Key(VIRTUAL_KEY.VK_SHIFT, up: false));
                inputs.Add(SyntheticInput.Key(VIRTUAL_KEY.VK_RETURN, up: false));
                inputs.Add(SyntheticInput.Key(VIRTUAL_KEY.VK_RETURN, up: true));
                inputs.Add(SyntheticInput.Key(VIRTUAL_KEY.VK_SHIFT, up: true));
                continue;
            }
            inputs.Add(Unicode(unit, up: false));
            inputs.Add(Unicode(unit, up: true));
        }
        return [.. inputs];
    }

    private static INPUT Unicode(char unit, bool up) => new()
    {
        type = INPUT_TYPE.INPUT_KEYBOARD,
        Anonymous = new INPUT._Anonymous_e__Union
        {
            ki = new KEYBDINPUT
            {
                wScan = unit,
                dwFlags = KEYBD_EVENT_FLAGS.KEYEVENTF_UNICODE | (up ? KEYBD_EVENT_FLAGS.KEYEVENTF_KEYUP : 0),
                dwExtraInfo = SyntheticInput.Tag,
            },
        },
    };
}
