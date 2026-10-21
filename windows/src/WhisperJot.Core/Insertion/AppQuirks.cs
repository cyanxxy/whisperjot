// Copyright 2026 Google LLC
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

namespace WhisperJot.Core.Insertion;

/// <summary>
/// Per-app insertion overrides, keyed by the lower-case executable name
/// without extension (<see cref="Session.DictationContext.TargetProcessName"/>).
/// </summary>
public static class AppQuirks
{
    /// <summary>
    /// Terminals: their accessibility trees often report no focused element, so
    /// "focus unknown" there still allows a paste, guarded by the foreground
    /// re-check. They also handle bracketed paste better than typed input.
    /// </summary>
    public static readonly IReadOnlySet<string> Terminals = new HashSet<string>(StringComparer.Ordinal)
    {
        "windowsterminal",
        "conhost",
        "openconsole",
        "wezterm-gui",
        "alacritty",
        "mintty",
        "putty",
        "kitty",
    };

    /// <summary>
    /// Apps that drop or reorder rapid synthesized Unicode keystrokes; they
    /// always get the clipboard paste.
    /// </summary>
    public static readonly IReadOnlySet<string> PasteOnly = new HashSet<string>(StringComparer.Ordinal)
    {
        "mstsc",     // Remote Desktop forwards scancodes, not Unicode
        "vmconnect", // Hyper-V console, likewise
    };

    /// <summary>Whether <paramref name="processName"/> is a terminal.</summary>
    public static bool IsTerminal(string? processName) => processName is not null && Terminals.Contains(processName);

    /// <summary>Whether text must be pasted rather than typed into <paramref name="processName"/>.</summary>
    public static bool MustPaste(string? processName) =>
        processName is not null && (PasteOnly.Contains(processName) || Terminals.Contains(processName));
}
