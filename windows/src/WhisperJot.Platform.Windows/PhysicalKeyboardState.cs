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
using WhisperJot.Core.Insertion;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Modifier state as the keyboard reports it (GetAsyncKeyState), which is what
/// synthesized input combines with.
/// </summary>
public sealed class PhysicalKeyboardState : IKeyboardState
{
    private static readonly VIRTUAL_KEY[] Modifiers =
    [
        VIRTUAL_KEY.VK_SHIFT, VIRTUAL_KEY.VK_CONTROL, VIRTUAL_KEY.VK_MENU, VIRTUAL_KEY.VK_LWIN, VIRTUAL_KEY.VK_RWIN,
    ];

    /// <inheritdoc/>
    public bool ModifierHeld => Modifiers.Any(key => PInvoke.GetAsyncKeyState((int)key) < 0);
}
