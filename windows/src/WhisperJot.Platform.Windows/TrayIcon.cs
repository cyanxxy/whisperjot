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

using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Recovery;
using Windows.Win32.UI.Shell;
using Windows.Win32.UI.WindowsAndMessaging;

namespace WhisperJot.Platform.Windows;

/// <summary>One entry in the tray menu; a null <paramref name="Label"/> is a separator.</summary>
/// <param name="Label">The text, or null for a separator.</param>
/// <param name="OnSelected">Runs on the UI thread when chosen.</param>
/// <param name="IsChecked">Draws a check mark, read each time the menu opens.</param>
public sealed record TrayMenuItem(string? Label, Action? OnSelected = null, Func<bool>? IsChecked = null)
{
    /// <summary>A separator line.</summary>
    public static TrayMenuItem Separator { get; } = new(Label: null);
}

/// <summary>
/// The notification-area icon: the Windows counterpart of the macOS menu-bar
/// item. Create and use it on a thread that pumps messages (the UI thread);
/// one per process.
/// </summary>
/// <remarks>
/// WinUI has no tray control, and the community ones lean on reflection that
/// Native AOT cannot keep, so this is plain Shell_NotifyIcon with a native popup
/// menu. The icon is re-added when Explorer restarts (TaskbarCreated), or it
/// would vanish for the rest of the session.
/// </remarks>
public sealed unsafe partial class TrayIcon : IDisposable
{
    private const uint CallbackMessage = PInvoke.WM_APP + 10;
    private const uint IconId = 1;
    private const uint FirstCommandId = 100;

    // NOTIFYICON_VERSION_4 messages (shellapi.h): NIN_SELECT = WM_USER, NIN_KEYSELECT = NIN_SELECT | NINF_KEY.
    private const uint NinSelect = PInvoke.WM_USER;
    private const uint NinKeySelect = PInvoke.WM_USER | 1;

    private const string WindowClassName = "WhisperJot.TrayIcon";

    private static TrayIcon? s_current;

    private readonly uint _taskbarCreated = PInvoke.RegisterWindowMessage("TaskbarCreated");
    private readonly IReadOnlyList<TrayMenuItem> _items;
    private readonly Action _onPrimaryClick;
    private readonly Action _quit;
    private readonly TimeSpan _quitDeadline;
    private readonly TimeProvider _time;
    private bool _ending;
    private bool _disposed;
    private readonly ILogger _log;
    private readonly HWND _window;
    private HICON _icon;
    private string _tooltip;

    /// <summary>Adds the icon to the notification area.</summary>
    /// <param name="iconPath">An .ico file, loaded at the small-icon size.</param>
    /// <param name="tooltip">Shown on hover.</param>
    /// <param name="items">The right-click menu.</param>
    /// <param name="onPrimaryClick">A left click (or Enter on the focused icon).</param>
    /// <param name="quit">Starts orderly termination on the window thread.</param>
    /// <param name="quitDeadline">Maximum time to pump the dispatcher during session end.</param>
    /// <param name="time">Monotonic clock for the shutdown deadline.</param>
    /// <param name="logger">Where a failing menu action is reported.</param>
    public TrayIcon(string iconPath, string tooltip, IReadOnlyList<TrayMenuItem> items, Action onPrimaryClick,
        Action quit, TimeSpan quitDeadline, TimeProvider time, ILogger logger)
    {
        _log = logger;
        if (Interlocked.CompareExchange(ref s_current, this, null) is not null)
        {
            throw new InvalidOperationException("Only one tray icon may exist per process.");
        }
        _items = items;
        _onPrimaryClick = onPrimaryClick;
        _quit = quit;
        _quitDeadline = quitDeadline;
        _time = time;
        _tooltip = tooltip;
        _window = CreateHiddenWindow();
        // Run elevated, the app would not hear Explorer's TaskbarCreated
        // broadcast: User Interface Privilege Isolation drops messages from a
        // lower integrity level unless the window lets them through
        // (ChangeWindowMessageFilterEx). Without it the icon is gone for good
        // after Explorer restarts. Harmless when not elevated.
        PInvoke.ChangeWindowMessageFilterEx(_window, _taskbarCreated, WINDOW_MESSAGE_FILTER_ACTION.MSGFLT_ALLOW, null);
        _icon = LoadIcon(iconPath);
        Add();
        // Restart Manager may reopen the upgraded app. Never replay a
        // protocol link or request crash/hang restarts (Microsoft Learn,
        // RegisterApplicationRestart, 2026-12-30).
        var result = PInvoke.RegisterApplicationRestart(string.Empty,
            REGISTER_APPLICATION_RESTART_FLAGS.RESTART_NO_CRASH | REGISTER_APPLICATION_RESTART_FLAGS.RESTART_NO_HANG);
        if (result.Failed)
        {
            Log.RestartRegistrationFailed(_log, result.Value);
        }
    }

    /// <summary>Changes the hover text (state, hints).</summary>
    public void SetTooltip(string tooltip)
    {
        _tooltip = tooltip;
        var data = Data(NOTIFY_ICON_DATA_FLAGS.NIF_TIP | NOTIFY_ICON_DATA_FLAGS.NIF_SHOWTIP);
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_MODIFY, &data);
    }

    /// <summary>Changes the icon (for example while recording).</summary>
    public void SetIcon(string iconPath)
    {
        var previous = _icon;
        _icon = LoadIcon(iconPath);
        var data = Data(NOTIFY_ICON_DATA_FLAGS.NIF_ICON);
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_MODIFY, &data);
        PInvoke.DestroyIcon(previous);
    }

    /// <summary>Removes the icon.</summary>
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        if (_ending)
        {
            PInvoke.ShutdownBlockReasonDestroy(_window);
        }
        var data = Data(0);
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_DELETE, &data);
        PInvoke.DestroyWindow(_window);
        PInvoke.DestroyIcon(_icon);
        Interlocked.CompareExchange(ref s_current, null, this);
    }

    private void Add()
    {
        var data = Data(NOTIFY_ICON_DATA_FLAGS.NIF_MESSAGE | NOTIFY_ICON_DATA_FLAGS.NIF_ICON
            | NOTIFY_ICON_DATA_FLAGS.NIF_TIP | NOTIFY_ICON_DATA_FLAGS.NIF_SHOWTIP);
        if (!PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_ADD, &data))
        {
            // Explorer may not be up yet at sign-in; TaskbarCreated adds it then.
            return;
        }
        // Version 4: select and context-menu events arrive in lParam, anchor in wParam.
        data.uVersion = PInvoke.NOTIFYICON_VERSION_4;
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_SETVERSION, &data);
    }

    private NOTIFYICONDATAW Data(NOTIFY_ICON_DATA_FLAGS flags) => new()
    {
        cbSize = (uint)sizeof(NOTIFYICONDATAW),
        hWnd = _window,
        uID = IconId,
        uFlags = flags,
        uCallbackMessage = CallbackMessage,
        hIcon = _icon,
        szTip = _tooltip.Length < 128 ? _tooltip : _tooltip[..127],
    };

    private static HICON LoadIcon(string path)
    {
        HANDLE handle;
        fixed (char* file = path)
        {
            handle = PInvoke.LoadImage(HINSTANCE.Null, file, GDI_IMAGE_TYPE.IMAGE_ICON,
                PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CXSMICON),
                PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_CYSMICON),
                IMAGE_FLAGS.LR_LOADFROMFILE);
        }
        return handle.IsNull
            ? throw new Win32Exception(Marshal.GetLastPInvokeError(), $"The tray icon {path} could not be loaded.")
            : (HICON)(nint)handle.Value;
    }

    private static HWND CreateHiddenWindow()
    {
        fixed (char* className = WindowClassName)
        {
            var windowClass = new WNDCLASSEXW
            {
                cbSize = (uint)sizeof(WNDCLASSEXW),
                lpfnWndProc = &WindowProc,
                lpszClassName = className,
            };
            // A second registration in the same process fails harmlessly.
            PInvoke.RegisterClassEx(&windowClass);
            // A real (hidden) top-level window, not a message-only one: the popup
            // menu needs a window that can become foreground to dismiss properly.
            var window = PInvoke.CreateWindowEx(0, className, null, WINDOW_STYLE.WS_POPUP, 0, 0, 0, 0,
                HWND.Null, HMENU.Null, HINSTANCE.Null, null);
            return window.IsNull
                ? throw new Win32Exception(Marshal.GetLastPInvokeError(), "The tray window could not be created.")
                : window;
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A window procedure must never let an exception unwind into Windows.")]
    private static LRESULT WindowProc(HWND window, uint message, WPARAM wParam, LPARAM lParam)
    {
        if (s_current is not { } tray || tray._window != window)
        {
            return PInvoke.DefWindowProc(window, message, wParam, lParam);
        }
        try
        {
            // Restart Manager guidelines, WM_QUERYENDSESSION and WM_ENDSESSION
            // (Microsoft Learn, 2026-12-30). Another app can veto a query.
            if (message == PInvoke.WM_QUERYENDSESSION)
            {
                return new LRESULT(1);
            }
            if (message == PInvoke.WM_ENDSESSION)
            {
                if (wParam.Value != 0 && !tray._ending)
                {
                    tray.EndSession();
                }
                return new LRESULT(0);
            }
            if (message == PInvoke.WM_CLOSE)
            {
                tray._quit();
                return new LRESULT(0);
            }
            if (tray.Handle(message, wParam, lParam))
            {
                return new LRESULT(0);
            }
        }
        catch (Exception e)
        {
            // An exception must never unwind into Windows: the click is lost, not the app.
            Log.ActionFailed(tray._log, e);
            return new LRESULT(0);
        }
        return PInvoke.DefWindowProc(window, message, wParam, lParam);
    }

    // Windows can terminate the process as soon as WM_ENDSESSION returns.
    // Finalization resumes on this thread, so a blocking Task.Wait would
    // strand it. Pump until Quit removes the tray or the deadline expires.
    // Microsoft Learn, MsgWaitForMultipleObjectsEx and PeekMessage, 2026-12-30.
    private void EndSession()
    {
        _ending = true;
        var started = _time.GetTimestamp();
        PInvoke.ShutdownBlockReasonCreate(_window, "Saving the current dictation.");
        _quit();
        while (!_disposed)
        {
            var remaining = _quitDeadline - _time.GetElapsedTime(started);
            if (remaining <= TimeSpan.Zero || !PumpOne(remaining))
            {
                break;
            }
        }
    }

    private static bool PumpOne(TimeSpan remaining)
    {
        if (PInvoke.MsgWaitForMultipleObjectsEx([], (uint)Math.Ceiling(remaining.TotalMilliseconds),
                QUEUE_STATUS_FLAGS.QS_ALLINPUT, MSG_WAIT_FOR_MULTIPLE_OBJECTS_EX_FLAGS.MWMO_INPUTAVAILABLE)
            != WAIT_EVENT.WAIT_OBJECT_0)
        {
            return false;
        }
        MSG message;
        if (PInvoke.PeekMessage(&message, HWND.Null, 0, 0, PEEK_MESSAGE_REMOVE_TYPE.PM_REMOVE))
        {
            if (message.message == PInvoke.WM_QUIT)
            {
                PInvoke.PostQuitMessage((int)message.wParam.Value);
                return false;
            }
            PInvoke.DispatchMessage(&message);
        }
        return true;
    }

    private bool Handle(uint message, WPARAM wParam, LPARAM lParam)
    {
        if (message == _taskbarCreated)
        {
            Add();
            return true;
        }
        if (message == PInvoke.WM_COMMAND)
        {
            var index = (int)((uint)wParam.Value & 0xFFFF) - (int)FirstCommandId;
            if (index >= 0 && index < _items.Count)
            {
                _items[index].OnSelected?.Invoke();
            }
            return true;
        }
        if (message != CallbackMessage)
        {
            return false;
        }
        var notification = (uint)(lParam.Value & 0xFFFF);
        switch (notification)
        {
            case NinSelect or NinKeySelect:
                _onPrimaryClick();
                break;
            case PInvoke.WM_CONTEXTMENU:
                // Version 4 puts the anchor point in wParam (x low word, y high word).
                ShowMenu((short)(wParam.Value & 0xFFFF), (short)((wParam.Value >> 16) & 0xFFFF));
                break;
        }
        return true;
    }

    private void ShowMenu(int x, int y)
    {
        var menu = PInvoke.CreatePopupMenu();
        try
        {
            for (var i = 0; i < _items.Count; i++)
            {
                var item = _items[i];
                if (item.Label is null)
                {
                    PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, default(PCWSTR));
                    continue;
                }
                var flags = MENU_ITEM_FLAGS.MF_STRING
                    | (item.IsChecked?.Invoke() == true ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
                fixed (char* label = item.Label)
                {
                    PInvoke.AppendMenu(menu, flags, FirstCommandId + (nuint)i, label);
                }
            }
            // Without this the menu does not close when the user clicks elsewhere.
            PInvoke.SetForegroundWindow(_window);
            PInvoke.TrackPopupMenuEx(menu, (uint)(TRACK_POPUP_MENU_FLAGS.TPM_RIGHTBUTTON | TRACK_POPUP_MENU_FLAGS.TPM_BOTTOMALIGN),
                x, y, _window, null);
            // Forces the task switch TrackPopupMenu's remarks call for, or the
            // next right-click's menu appears and closes at once.
            PInvoke.PostMessage(_window, PInvoke.WM_NULL, default, default);
        }
        finally
        {
            PInvoke.DestroyMenu(menu);
        }
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Warning, Message = "Registering for restart after an update failed ({Result})")]
        public static partial void RestartRegistrationFailed(ILogger logger, int result);

        [LoggerMessage(Level = LogLevel.Error, Message = "A tray menu action failed")]
        public static partial void ActionFailed(ILogger logger, Exception exception);
    }
}
