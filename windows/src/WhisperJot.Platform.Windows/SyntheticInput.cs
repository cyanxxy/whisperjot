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

using Windows.Win32;
using Windows.Win32.UI.Input.KeyboardAndMouse;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Keystrokes this app injects, tagged so its own keyboard hook recognises and
/// ignores them: otherwise a paste's Ctrl+V would read as typing and abort the
/// next dictation.
/// </summary>
internal static class SyntheticInput
{
    /// <summary>Carried in <c>dwExtraInfo</c> of every event we inject ("WJ" + 0x01).</summary>
    public const nuint Tag = 0x574A_0001;

    /// <summary>An unassigned virtual key: pressing it between Alt's press and release stops the menu bar activating.</summary>
    public const VIRTUAL_KEY MenuMaskKey = (VIRTUAL_KEY)0xE8;

    /// <summary>One tagged key event; <paramref name="extended"/> marks right-hand modifiers and navigation keys.</summary>
    /// <remarks>
    /// Carries the key's scan code as well as its virtual key. Remote Desktop,
    /// Hyper-V and games read scan codes, and a zero there arrived as no key at
    /// all while SendInput still reported success.
    /// </remarks>
    public static INPUT Key(VIRTUAL_KEY key, bool up, bool extended = false) => new()
    {
        type = INPUT_TYPE.INPUT_KEYBOARD,
        Anonymous = new INPUT._Anonymous_e__Union
        {
            ki = new KEYBDINPUT
            {
                wVk = key,
                wScan = (ushort)PInvoke.MapVirtualKey((uint)key, MAP_VIRTUAL_KEY_TYPE.MAPVK_VK_TO_VSC),
                dwFlags = (up ? KEYBD_EVENT_FLAGS.KEYEVENTF_KEYUP : 0)
                    | (extended ? KEYBD_EVENT_FLAGS.KEYEVENTF_EXTENDEDKEY : 0),
                dwExtraInfo = Tag,
            },
        },
    };

    /// <summary>Sends <paramref name="inputs"/> and returns whether all of them were accepted.</summary>
    public static bool Send(ReadOnlySpan<INPUT> inputs) => SendCount(inputs) == inputs.Length;

    // SendInput returns the number of events inserted in serial order
    // (Win32 SendInput reference, 2026-12-27). Do not replay an accepted prefix.
    public static unsafe int SendCount(ReadOnlySpan<INPUT> inputs) =>
        checked((int)PInvoke.SendInput(inputs, sizeof(INPUT)));
}
