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
/// What the user holds to dictate: one modifier key, or a modifier plus a key.
/// Windows has no <c>fn</c> key event, so these are keys a low-level keyboard
/// hook can see on its own. The virtual-key mapping lives in the platform
/// layer; this is the policy.
/// </summary>
/// <remarks>
/// The Copilot key is deliberately absent: Windows reports it as Win+Shift+F23,
/// and the Win release that follows opens Start. Stable ids for settings live
/// in <c>HotkeyKeyIds</c>; append new members, never reorder.
/// </remarks>
public enum HotkeyKey
{
    /// <summary>Right Ctrl: on every keyboard, and rarely used alone.</summary>
    RightControl,
    /// <summary>Right Alt. On layouts where it is AltGr it types characters, so it is not the default.</summary>
    RightAlt,
    /// <summary>
    /// Left Ctrl. Every Ctrl shortcut briefly starts the microphone, then
    /// cancels silently (the accidental-chord rule).
    /// </summary>
    LeftControl,
    /// <summary>Left Alt; like Left Ctrl, Alt shortcuts start and silently cancel.</summary>
    LeftAlt,
    /// <summary>Hold Ctrl, then Win. Nothing starts until both are down.</summary>
    ControlWin,
    /// <summary>Hold Ctrl, then Space. That Space never reaches the app (no input-method switch).</summary>
    ControlSpace,
    /// <summary>Hold Alt, then Space. That Space never reaches the app (no window menu).</summary>
    AltSpace,
}

/// <summary>Policy that depends on which key is the dictation key.</summary>
public static class HotkeyKeyPolicy
{
    /// <summary>The key a fresh install uses.</summary>
    public const HotkeyKey Default = HotkeyKey.RightControl;

    /// <summary>Every choice, in the order Settings lists them.</summary>
    public static IReadOnlyList<HotkeyKey> All { get; } =
    [
        HotkeyKey.RightControl, HotkeyKey.RightAlt, HotkeyKey.LeftControl, HotkeyKey.LeftAlt,
        HotkeyKey.ControlWin, HotkeyKey.ControlSpace, HotkeyKey.AltSpace,
    ];

    /// <summary>Whether the binding is a modifier plus a key, rather than one key.</summary>
    public static bool IsCombo(this HotkeyKey key) => key is HotkeyKey.ControlWin or HotkeyKey.ControlSpace or HotkeyKey.AltSpace;

    /// <summary>
    /// How long the key must already be down before Space counts as the
    /// hands-free lock rather than a system chord (Ctrl+Space switches input
    /// method, Alt+Space opens the window menu). A combo is already deliberate,
    /// and its Space is never a system chord: the next Space locks at once.
    /// </summary>
    public static TimeSpan SpaceLockMinimumHold(this HotkeyKey key) => key switch
    {
        HotkeyKey.RightControl or HotkeyKey.RightAlt or HotkeyKey.LeftControl or HotkeyKey.LeftAlt
            => HotkeyTuning.ModifierSpaceLockDelay,
        HotkeyKey.ControlWin or HotkeyKey.ControlSpace or HotkeyKey.AltSpace => TimeSpan.Zero,
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, "Unknown hotkey."),
    };

    /// <summary>
    /// Whether releasing the binding would open the focused app's menu bar
    /// (Alt pressed and released with nothing the app saw in between), so the
    /// release must be masked.
    /// </summary>
    public static bool MasksMenuOnRelease(this HotkeyKey key) => key is HotkeyKey.RightAlt or HotkeyKey.LeftAlt or HotkeyKey.AltSpace;

    /// <summary>How to dictate with <paramref name="key"/>, for Settings.</summary>
    public static string HowToUse(this HotkeyKey key)
    {
        var name = key.DisplayName();
        return key switch
        {
            HotkeyKey.ControlWin or HotkeyKey.ControlSpace or HotkeyKey.AltSpace =>
                $"Hold {Modifier(key)}, then press {Second(key)}, and speak; let go of {Modifier(key)} to insert. "
                + $"For hands-free, press Space while still holding {Modifier(key)}; press {name} again to stop. Esc cancels.",
            HotkeyKey.LeftControl or HotkeyKey.LeftAlt =>
                $"Hold {name} and speak; let go to insert. Tap Space while holding it for hands-free; press it again to stop. "
                + $"Esc cancels. Shortcuts with {name} still work; each one briefly starts the microphone, then cancels without a sound.",
            _ => $"Hold {name} and speak; let go to insert. Tap Space while holding it for hands-free; press it again to stop. Esc cancels.",
        };
    }

    private static string Modifier(HotkeyKey key) => key is HotkeyKey.AltSpace ? "Alt" : "Ctrl";

    private static string Second(HotkeyKey key) => key is HotkeyKey.ControlWin ? "Win" : "Space";

    /// <summary>The key's name in Settings and coaching copy.</summary>
    public static string DisplayName(this HotkeyKey key) => key switch
    {
        HotkeyKey.RightControl => "Right Ctrl",
        HotkeyKey.RightAlt => "Right Alt",
        HotkeyKey.LeftControl => "Left Ctrl",
        HotkeyKey.LeftAlt => "Left Alt",
        HotkeyKey.ControlWin => "Ctrl + Win",
        HotkeyKey.ControlSpace => "Ctrl + Space",
        HotkeyKey.AltSpace => "Alt + Space",
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, "Unknown hotkey."),
    };
}
