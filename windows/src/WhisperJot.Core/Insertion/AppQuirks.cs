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

/// <summary>The keystroke that pastes the clipboard in an app.</summary>
public enum PasteChord
{
    /// <summary>Ctrl+V, nearly everywhere (and the Windows console host).</summary>
    CtrlV,
    /// <summary>Ctrl+Shift+V: terminals keep Ctrl+V for the shell.</summary>
    CtrlShiftV,
    /// <summary>Shift+Insert: terminals with no Ctrl paste shortcut by default.</summary>
    ShiftInsert,
}

/// <summary>
/// Per-app insertion overrides, keyed by the lower-case executable name
/// without extension (<see cref="Session.DictationContext.TargetProcessName"/>).
/// </summary>
public static class AppQuirks
{
    /// <summary>
    /// Terminals, with the keystroke each pastes on out of the box. Ctrl+V in
    /// most of them is a character for the shell, so a Ctrl+V paste reported
    /// "inserted" while nothing arrived. Typing is no better: a typed line
    /// break is an Enter, which runs the half-dictated command. Defaults as
    /// documented, checked 2026-11-12: Windows Terminal's defaults.json binds
    /// Ctrl+Shift+V (its Ctrl+V lives in the user's settings.json and WSL users
    /// remove it); wezterm and Alacritty bind Ctrl+Shift+V, their Shift+Insert
    /// pastes the selection, not the clipboard; PuTTY and mintty paste on
    /// Shift+Insert, mintty's Ctrl+Shift shortcuts being off by default; the
    /// console host takes Ctrl+V while its Ctrl key shortcuts are on, the default.
    /// A classic console window is reported as owned by the program attached
    /// to it rather than by the console host, so the shells are listed too.
    /// </summary>
    public static readonly IReadOnlyDictionary<string, PasteChord> Terminals = new Dictionary<string, PasteChord>(StringComparer.Ordinal)
    {
        ["windowsterminal"] = PasteChord.CtrlShiftV,
        ["conhost"] = PasteChord.CtrlV,
        ["openconsole"] = PasteChord.CtrlV,
        ["cmd"] = PasteChord.CtrlV,
        ["powershell"] = PasteChord.CtrlV,
        ["pwsh"] = PasteChord.CtrlV,
        ["wsl"] = PasteChord.CtrlV,
        ["wezterm-gui"] = PasteChord.CtrlShiftV,
        ["alacritty"] = PasteChord.CtrlShiftV,
        ["kitty"] = PasteChord.CtrlShiftV,
        ["mintty"] = PasteChord.ShiftInsert,
        ["putty"] = PasteChord.ShiftInsert,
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

    /// <summary>Whether text must be pasted rather than typed into <paramref name="processName"/>.</summary>
    public static bool MustPaste(string? processName) =>
        processName is not null && (PasteOnly.Contains(processName) || Terminals.ContainsKey(processName));

    /// <summary>The keystroke that pastes in <paramref name="processName"/>.</summary>
    public static PasteChord PasteChordFor(string? processName) =>
        processName is not null && Terminals.TryGetValue(processName, out var chord) ? chord : PasteChord.CtrlV;
}
