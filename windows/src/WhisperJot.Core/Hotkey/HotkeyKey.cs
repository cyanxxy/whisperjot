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

namespace WhisperJot.Core.Hotkey;

/// <summary>
/// A key the user can hold to dictate. Windows has no <c>fn</c> key event, so
/// these are keys a low-level keyboard hook can see on its own. The virtual-key
/// mapping lives in the platform layer; this is the policy.
/// </summary>
/// <remarks>
/// The Copilot key is deliberately absent: Windows reports it as Win+Shift+F23,
/// and the Win release that follows opens Start.
/// </remarks>
public enum HotkeyKey
{
    /// <summary>Right Ctrl: on every keyboard, and rarely used alone.</summary>
    RightControl,
    /// <summary>Right Alt. On layouts where it is AltGr it types characters, so it is not the default.</summary>
    RightAlt,
}

/// <summary>Policy that depends on which key is the dictation key.</summary>
public static class HotkeyKeyPolicy
{
    /// <summary>The key a fresh install uses.</summary>
    public const HotkeyKey Default = HotkeyKey.RightControl;

    /// <summary>
    /// How long the key must already be down before Space counts as the
    /// hands-free lock rather than a system chord (Ctrl+Space switches input
    /// method, Alt+Space opens the window menu).
    /// </summary>
    public static TimeSpan SpaceLockMinimumHold(this HotkeyKey key) => key switch
    {
        HotkeyKey.RightControl or HotkeyKey.RightAlt => HotkeyTuning.ModifierSpaceLockDelay,
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, "Unknown hotkey."),
    };

    /// <summary>The key's name in Settings and coaching copy.</summary>
    public static string DisplayName(this HotkeyKey key) => key switch
    {
        HotkeyKey.RightControl => "Right Ctrl",
        HotkeyKey.RightAlt => "Right Alt",
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, "Unknown hotkey."),
    };
}
