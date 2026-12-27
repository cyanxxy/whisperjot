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
    public async Task<int> TypeTextAsync(string text, Func<bool> stillTarget, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(text);
        ArgumentNullException.ThrowIfNull(stillTarget);
        foreach (var chunk in TypingChunks.Split(text, ChunkCharacters))
        {
            var (start, length) = chunk.GetOffsetAndLength(text.Length);
            if (start > 0)
            {
                await Task.Delay(ChunkGap, _time, cancellationToken);
            }
            if (!stillTarget())
            {
                return start;
            }
            var inputs = UnicodeInputs(text.AsSpan(start, length));
            var sent = SyntheticInput.SendCount(inputs);
            if (sent != inputs.Length)
            {
                return start + AcceptedCharacters(text.AsSpan(start, length), inputs, sent);
            }
        }
        return text.Length;
    }

    // A character lands on key-down. Finish only outstanding releases,
    // leaving the coordinator to decide whether the suffix is still safe.
    private static int AcceptedCharacters(ReadOnlySpan<char> text, ReadOnlySpan<INPUT> inputs, int sent)
    {
        int count = 0, offset = 0;
        while (offset < sent)
        {
            var newline = text[count] is '\r' or '\n';
            var end = offset + (newline ? 4 : 2);
            if (newline && sent == offset + 1)
            {
                SyntheticInput.Send(inputs[(end - 1)..end]); // Shift alone
                break;
            }
            count += text[count..].StartsWith("\r\n", StringComparison.Ordinal) ? 2 : 1;
            if (sent < end)
            {
                SyntheticInput.Send(inputs[sent..end]);
            }
            offset = end;
        }
        return count;
    }

    /// <inheritdoc/>
    public async Task<bool> PressPasteAsync(PasteChord chord, CancellationToken cancellationToken)
    {
        var (modifiers, key, extended) = Keys(chord);
        var presses = modifiers.Select(m => SyntheticInput.Key(m, up: false))
            .Append(SyntheticInput.Key(key, up: false, extended)).ToArray();
        var accepted = SyntheticInput.SendCount(presses);
        if (accepted != presses.Length)
        {
            if (accepted > 0)
            {
                SyntheticInput.Send(modifiers.Take(accepted).Reverse().Select(m => SyntheticInput.Key(m, up: true)).ToArray());
            }
            return false;
        }
        await Task.Delay(PasteKeyGap, _time, CancellationToken.None); // the releases must always follow
        var releases = modifiers.Reverse().Select(m => SyntheticInput.Key(m, up: true))
            .Prepend(SyntheticInput.Key(key, up: true, extended)).ToArray();
        if (!SyntheticInput.Send(releases))
        {
            // The paste is already delivered, so this is not a failed paste — but
            // a modifier left down turns what the user types next into
            // shortcuts, so the release is worth one more try.
            await Task.Delay(PasteKeyGap, _time, CancellationToken.None);
            _ = SyntheticInput.Send(releases);
        }
        return true;
    }

    /// <summary>Insert is on the navigation cluster, so it is an extended key.</summary>
    private static (VIRTUAL_KEY[] Modifiers, VIRTUAL_KEY Key, bool Extended) Keys(PasteChord chord) => chord switch
    {
        PasteChord.CtrlShiftV => ([VIRTUAL_KEY.VK_CONTROL, VIRTUAL_KEY.VK_SHIFT], VIRTUAL_KEY.VK_V, false),
        PasteChord.ShiftInsert => ([VIRTUAL_KEY.VK_SHIFT], VIRTUAL_KEY.VK_INSERT, true),
        _ => ([VIRTUAL_KEY.VK_CONTROL], VIRTUAL_KEY.VK_V, false),
    };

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
