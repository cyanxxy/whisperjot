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
/// Turns a window into an overlay that floats above everything and never takes
/// focus: the pill. If it could become the foreground window, a click on it
/// would move focus, and the text would be inserted into the pill instead of
/// the app the user was dictating into.
/// </summary>
public static class OverlayWindow
{
    /// <summary>Applies the overlay styles: no activation, no taskbar button, always on top.</summary>
    public static void Apply(nint window)
    {
        var handle = (HWND)window;
        var extended = (WINDOW_EX_STYLE)PInvoke.GetWindowLong(handle, WINDOW_LONG_PTR_INDEX.GWL_EXSTYLE);
        extended |= WINDOW_EX_STYLE.WS_EX_NOACTIVATE | WINDOW_EX_STYLE.WS_EX_TOOLWINDOW | WINDOW_EX_STYLE.WS_EX_TOPMOST;
        extended &= ~WINDOW_EX_STYLE.WS_EX_APPWINDOW;
        PInvoke.SetWindowLong(handle, WINDOW_LONG_PTR_INDEX.GWL_EXSTYLE, (int)extended);
        // Style changes take effect on the next frame change.
        PInvoke.SetWindowPos(handle, HWND.HWND_TOPMOST, 0, 0, 0, 0,
            SET_WINDOW_POS_FLAGS.SWP_NOMOVE | SET_WINDOW_POS_FLAGS.SWP_NOSIZE
            | SET_WINDOW_POS_FLAGS.SWP_NOACTIVATE | SET_WINDOW_POS_FLAGS.SWP_FRAMECHANGED);
    }

    /// <summary>Shows the window without activating it.</summary>
    public static void ShowWithoutActivating(nint window)
    {
        var handle = (HWND)window;
        PInvoke.ShowWindow(handle, SHOW_WINDOW_CMD.SW_SHOWNOACTIVATE);
        PInvoke.SetWindowPos(handle, HWND.HWND_TOPMOST, 0, 0, 0, 0,
            SET_WINDOW_POS_FLAGS.SWP_NOMOVE | SET_WINDOW_POS_FLAGS.SWP_NOSIZE | SET_WINDOW_POS_FLAGS.SWP_NOACTIVATE);
    }

    /// <summary>The window's scale factor (1.0 at 96 DPI), for sizing it in physical pixels.</summary>
    public static double ScaleFor(nint window)
    {
        var dpi = PInvoke.GetDpiForWindow((HWND)window);
        return dpi == 0 ? 1.0 : dpi / 96.0;
    }

    /// <summary>Hides the window.</summary>
    public static void Hide(nint window) => PInvoke.ShowWindow((HWND)window, SHOW_WINDOW_CMD.SW_HIDE);
}
