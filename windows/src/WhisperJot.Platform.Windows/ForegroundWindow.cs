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

using System.Diagnostics;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security;
using Windows.Win32.System.Threading;
using Windows.Win32.UI.WindowsAndMessaging;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;

namespace WhisperJot.Platform.Windows;

/// <summary>The foreground window and the process behind it.</summary>
public sealed class ForegroundWindow : IForegroundWindow
{
    private static readonly bool s_selfElevated = IsElevated(Environment.ProcessId) ?? false;

    /// <inheritdoc/>
    public int? ProcessId => ForegroundProcessId();

    /// <inheritdoc/>
    // GetForegroundWindow may return null during a switch (Win32 reference, 2026-12-27).
    public long WindowId => (nint)PInvoke.GetForegroundWindow();

    /// <inheritdoc/>
    public DictationContext Current => CaptureContext();

    /// <inheritdoc/>
    /// <remarks>
    /// User Interface Privilege Isolation drops input sent from a less
    /// privileged process to an elevated one, without an error. When the target's
    /// elevation cannot even be queried, it is treated as elevated: the clipboard
    /// fallback is safe, a silently dropped paste is not.
    /// </remarks>
    public bool AcceptsSyntheticInput =>
        s_selfElevated || ForegroundProcessId() is not int pid || IsElevated(pid) == false;

    /// <inheritdoc/>
    public unsafe bool IsShellSurface
    {
        get
        {
            var foreground = PInvoke.GetForegroundWindow();
            uint pid;
            var thread = foreground.IsNull ? 0 : PInvoke.GetWindowThreadProcessId(foreground, &pid);
            if (thread == 0)
            {
                return false; // no window at all is the caller's own case
            }
            var info = new GUITHREADINFO { cbSize = (uint)sizeof(GUITHREADINFO) };
            var focus = PInvoke.GetGUIThreadInfo(thread, ref info) && !info.hwndFocus.IsNull ? ClassName(info.hwndFocus) : null;
            return ShellSurface.TakesNoText(Current.TargetProcessName, ClassName(foreground), focus);
        }
    }

    /// <summary>The app the user is dictating into, captured at key-down.</summary>
    public static DictationContext CaptureContext()
    {
        if (ForegroundProcessId() is not int pid)
        {
            return DictationContext.Empty;
        }
        var path = ImagePath(pid);
        // The lowercased name is a lookup key (quirks, history), never a security decision.
#pragma warning disable CA1308
        return new DictationContext(
            TargetProcessName: path is null ? null : Path.GetFileNameWithoutExtension(path).ToLowerInvariant(),
            TargetAppName: path is null ? null : DisplayName(path),
            TargetProcessId: pid);
#pragma warning restore CA1308
    }

    /// <summary>
    /// Where typed keys would go, asked of the window manager rather than UI
    /// Automation: Windows delivers keystrokes to the focus window of the
    /// foreground thread (GetGUIThreadInfo, learn.microsoft.com, as of
    /// 2026-10-21). Focus inside the target's foreground window counts as the
    /// target even when another process draws it (WebView2, a Store app's
    /// content); an open menu would take the keys, so it does not.
    /// </summary>
    public static unsafe FocusVerdict KeyboardFocus(int? targetProcessId)
    {
        if (targetProcessId is not int target)
        {
            return FocusVerdict.Unknown;
        }
        var foreground = PInvoke.GetForegroundWindow();
        if (foreground.IsNull)
        {
            return FocusVerdict.Unknown;
        }
        uint pid;
        var thread = PInvoke.GetWindowThreadProcessId(foreground, &pid);
        if (thread == 0 || pid == 0)
        {
            return FocusVerdict.Unknown;
        }
        // The same resolution as the target's, or every Store app would read
        // as focus elsewhere: its frame belongs to ApplicationFrameHost.
        if (AppProcessId(foreground, (int)pid) != target)
        {
            return FocusVerdict.Elsewhere;
        }
        var info = new GUITHREADINFO { cbSize = (uint)sizeof(GUITHREADINFO) };
        if (!PInvoke.GetGUIThreadInfo(thread, ref info))
        {
            return FocusVerdict.InTarget; // the thread is mid-activation; its window is still the target's
        }
        const GUITHREADINFO_FLAGS menus =
            GUITHREADINFO_FLAGS.GUI_INMENUMODE | GUITHREADINFO_FLAGS.GUI_POPUPMENUMODE | GUITHREADINFO_FLAGS.GUI_SYSTEMMENUMODE;
        if ((info.flags & menus) != 0)
        {
            return FocusVerdict.Elsewhere;
        }
        // hwndFocus can be empty while a window is losing activation.
        var focus = info.hwndFocus.IsNull ? foreground : info.hwndFocus;
        return PInvoke.GetAncestor(focus, GET_ANCESTOR_FLAGS.GA_ROOT) == foreground ? FocusVerdict.InTarget : FocusVerdict.Elsewhere;
    }

    private static unsafe int? ForegroundProcessId()
    {
        var window = PInvoke.GetForegroundWindow();
        if (window.IsNull)
        {
            return null; // the secure desktop, or nothing has focus
        }
        uint pid;
        return PInvoke.GetWindowThreadProcessId(window, &pid) == 0 || pid == 0 ? null : AppProcessId(window, (int)pid);
    }

    /// <summary>
    /// The app behind <paramref name="window"/>. A Store (UWP) app's top-level
    /// window is a frame drawn by ApplicationFrameHost, with the app's own
    /// window as a child owned by the app's process; without this every Store
    /// app is "Application Frame Host" in History and no per-app quirk can
    /// match it.
    /// </summary>
    private static unsafe int AppProcessId(HWND window, int ownerPid)
    {
        if (!IsStoreAppFrame(window))
        {
            return ownerPid;
        }
        var search = new HostedAppSearch { Host = (uint)ownerPid };
        PInvoke.EnumChildWindows(window, &FindHostedApp, new LPARAM((nint)(&search)));
        return search.Found != 0 ? (int)search.Found : ownerPid;
    }

    /// <summary>
    /// Whether <paramref name="window"/> is ApplicationFrameHost's frame, told by
    /// its window class: no process is opened, which matters because this runs
    /// on every foreground check, menu-wait polls included.
    /// </summary>
    private static bool IsStoreAppFrame(HWND window) => ClassName(window) == "ApplicationFrameWindow";

    /// <summary>The window's class, or empty when it has gone. 256 is the longest a class name can be (WNDCLASSEX).</summary>
    private static unsafe string ClassName(HWND window)
    {
        Span<char> buffer = stackalloc char[257];
        fixed (char* pointer = buffer)
        {
            var length = PInvoke.GetClassName(window, pointer, buffer.Length);
            return new string(buffer[..Math.Max(length, 0)]);
        }
    }

    private struct HostedAppSearch
    {
        public uint Host;
        public uint Found;
    }

    /// <summary>
    /// EnumChildWindows walks every descendant, not only direct children
    /// (learn.microsoft.com, checked 2026-11-12); the first owned by another
    /// process is the app.
    /// </summary>
    [System.Runtime.InteropServices.UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static unsafe BOOL FindHostedApp(HWND child, LPARAM state)
    {
        var search = (HostedAppSearch*)state.Value;
        uint pid;
        if (PInvoke.GetWindowThreadProcessId(child, &pid) != 0 && pid != 0 && pid != search->Host)
        {
            search->Found = pid;
            return false;
        }
        return true;
    }

    /// <summary>Whether <paramref name="pid"/> runs elevated, or null when its token cannot be read.</summary>
    private static unsafe bool? IsElevated(int pid)
    {
        var process = PInvoke.OpenProcess(PROCESS_ACCESS_RIGHTS.PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (process.IsNull)
        {
            return null;
        }
        try
        {
            HANDLE token;
            if (!PInvoke.OpenProcessToken(process, TOKEN_ACCESS_MASK.TOKEN_QUERY, &token))
            {
                return null;
            }
            try
            {
                TOKEN_ELEVATION elevation;
                uint length;
                return PInvoke.GetTokenInformation(
                    token, TOKEN_INFORMATION_CLASS.TokenElevation, &elevation, (uint)sizeof(TOKEN_ELEVATION), &length)
                    ? elevation.TokenIsElevated != 0
                    : null;
            }
            finally
            {
                PInvoke.CloseHandle(token);
            }
        }
        finally
        {
            PInvoke.CloseHandle(process);
        }
    }

    private static unsafe string? ImagePath(int pid)
    {
        var process = PInvoke.OpenProcess(PROCESS_ACCESS_RIGHTS.PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (process.IsNull)
        {
            return null;
        }
        try
        {
            Span<char> buffer = stackalloc char[1024];
            fixed (char* pointer = buffer)
            {
                var size = (uint)buffer.Length;
                return PInvoke.QueryFullProcessImageName(process, PROCESS_NAME_FORMAT.PROCESS_NAME_WIN32, pointer, &size)
                    ? new string(pointer, 0, (int)size)
                    : null;
            }
        }
        finally
        {
            PInvoke.CloseHandle(process);
        }
    }

    /// <summary>The app's own name ("Microsoft Outlook"), falling back to the file name.</summary>
    private static string DisplayName(string path)
    {
        try
        {
            var description = FileVersionInfo.GetVersionInfo(path).FileDescription;
            return string.IsNullOrWhiteSpace(description) ? Path.GetFileNameWithoutExtension(path) : description.Trim();
        }
        catch (FileNotFoundException)
        {
            return Path.GetFileNameWithoutExtension(path);
        }
    }
}
