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
/// The parts of the Windows shell that hold focus but take no text: the desktop,
/// the taskbars, and the hidden-icons flyout. All belong to Explorer, whose
/// folder windows do take text, so the window class is what tells them apart.
/// </summary>
/// <remarks>
/// The classes and the rename-box exception are Hex's (<c>anomalyco/hex</c>,
/// <c>paste_target.rs</c>, MIT, read 2026-11-25): its users lost dictations to
/// each of them.
/// </remarks>
public static class ShellSurface
{
    private static readonly HashSet<string> s_classes = new(StringComparer.OrdinalIgnoreCase)
    {
        "Progman",
        "WorkerW",
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "TopLevelWindowForOverflowXamlIsland",
    };

    /// <summary>Whether text sent to this window would be lost in the shell.</summary>
    /// <param name="processName">The executable behind the window, without extension.</param>
    /// <param name="windowClass">The foreground window's class.</param>
    /// <param name="focusClass">The class of the control with the keyboard, if known.</param>
    public static bool TakesNoText(string? processName, string windowClass, string? focusClass)
    {
        ArgumentNullException.ThrowIfNull(windowClass);
        return string.Equals(processName, "explorer", StringComparison.OrdinalIgnoreCase)
            && s_classes.Contains(windowClass)
            && !IsTextBox(focusClass);
    }

    /// <summary>The box a desktop icon is renamed in, the one thing here that takes text.</summary>
    private static bool IsTextBox(string? focusClass) =>
        focusClass is not null
        && (focusClass.Equals("Edit", StringComparison.OrdinalIgnoreCase)
            || focusClass.StartsWith("RichEdit", StringComparison.OrdinalIgnoreCase));
}
