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
using Windows.Win32.Foundation;
using Windows.Win32.UI.WindowsAndMessaging;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// A native message box, for the one case that warrants something modal: the
/// app could not start at all, so there is no tray icon or window to say so.
/// Dictation errors are never modal; they go to the pill and History.
/// </summary>
public static class NativeDialog
{
    /// <summary>Shows an error and waits for the user to dismiss it.</summary>
    public static void ShowError(string title, string message) =>
        PInvoke.MessageBox(HWND.Null, message, title, MESSAGEBOX_STYLE.MB_OK | MESSAGEBOX_STYLE.MB_ICONERROR);
}
