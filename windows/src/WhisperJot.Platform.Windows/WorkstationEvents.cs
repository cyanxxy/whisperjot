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

using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Power;
using Windows.Win32.UI.WindowsAndMessaging;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Session lock and unlock, sleep and resume, as Windows reports them. Across
/// any of these the keyboard hook can miss a key-up (the secure desktop takes
/// the keyboard, a sleeping PC sends nothing), and a recording would keep
/// running behind the lock screen.
/// </summary>
/// <remarks>
/// A message-only window on a thread of its own. Both registrations deliver to
/// that window directly rather than by broadcast, which message-only windows do
/// not receive: WTSRegisterSessionNotification sends WM_WTSSESSION_CHANGE to the
/// registered window, and RegisterSuspendResumeNotification with
/// DEVICE_NOTIFY_WINDOW_HANDLE sends WM_POWERBROADCAST to it (Windows 8 and
/// later). Both from learn.microsoft.com, checked 2026-11-12. Events are raised
/// on this class's thread and must return at once.
/// </remarks>
public sealed unsafe partial class WorkstationEvents : IDisposable
{
    private const string WindowClassName = "WhisperJot.WorkstationEvents";

    // wtsapi32.h and winuser.h values, as WM_WTSSESSION_CHANGE and WM_POWERBROADCAST define them.
    private const uint WtsSessionChange = 0x02B1;
    private const nuint WtsSessionLock = 0x7;
    private const nuint WtsSessionUnlock = 0x8;
    private const uint PowerBroadcast = 0x0218;
    private const nuint PbtApmSuspend = 0x4;
    private const nuint PbtApmResumeSuspend = 0x7;
    private const nuint PbtApmResumeAutomatic = 0x12;
    private const uint NotifyForThisSession = 0;
    private const uint DeviceNotifyWindowHandle = 0;
    private const uint TimerMessage = 0x0113; // WM_TIMER

    // WTSRegisterSessionNotification fails with RPC_S_INVALID_BINDING until
    // Remote Desktop Services is up, which at sign-in can be after this app
    // starts (wtsapi32 docs, checked 2026-11-12). It is retried on a timer.
    private const int RpcInvalidBinding = 1702;
    private const nuint RegisterRetryTimer = 1;
    private const uint RegisterRetryMilliseconds = 5_000;
    private const int RegisterRetryLimit = 24; // two minutes

    private int _registerRetries;

    private static WorkstationEvents? s_current;

    private readonly ILogger _log;
    private readonly Thread _thread;
    private readonly TaskCompletionSource _ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private volatile uint _threadId;
    private HWND _window;

    /// <summary>Creates the watcher; call <see cref="StartAsync"/> to begin.</summary>
    public WorkstationEvents(ILogger logger)
    {
        _log = logger;
        _thread = new Thread(Run) { IsBackground = true, Name = "WhisperJot workstation events" };
    }

    /// <summary>The session was locked (Win+L, the screen saver, a fast user switch).</summary>
    public event EventHandler? Locked;

    /// <summary>The session was unlocked.</summary>
    public event EventHandler? Unlocked;

    /// <summary>The PC is going to sleep.</summary>
    public event EventHandler? Suspending;

    /// <summary>The PC woke up.</summary>
    public event EventHandler? Resumed;

    /// <summary>
    /// Starts watching. Completes once the window is up, or once it is known
    /// it cannot be: then only the hook's periodic refresh repairs a missed
    /// key-up, which is a slower repair, not a reason for the app not to start.
    /// </summary>
    public Task StartAsync(CancellationToken cancellationToken)
    {
        if (Interlocked.CompareExchange(ref s_current, this, null) is not null)
        {
            throw new InvalidOperationException("Only one workstation watcher may run per process.");
        }
        _thread.Start();
        return _ready.Task.WaitAsync(cancellationToken);
    }

    /// <summary>Stops watching and ends the thread.</summary>
    public void Dispose()
    {
        if (_threadId != 0)
        {
            PInvoke.PostThreadMessage(_threadId, PInvoke.WM_QUIT, default, default);
            _thread.Join(TimeSpan.FromSeconds(2));
        }
        Interlocked.CompareExchange(ref s_current, null, this);
    }

    private void Run()
    {
        MSG message;
        PInvoke.PeekMessage(&message, HWND.Null, PInvoke.WM_USER, PInvoke.WM_USER, PEEK_MESSAGE_REMOVE_TYPE.PM_NOREMOVE);
        _threadId = PInvoke.GetCurrentThreadId();
        _window = CreateWindow();
        if (_window.IsNull)
        {
            Log.RegistrationFailed(_log, "any workstation", Marshal.GetLastPInvokeError());
            _ready.TrySetResult();
            return;
        }
        // Without either registration the hook's 30-second refresh still repairs
        // a missed key-up; it just takes longer, so a failure is logged, not fatal.
        RegisterForSessionChanges();

        var power = PInvoke.RegisterSuspendResumeNotification((HANDLE)(nint)_window.Value, (REGISTER_NOTIFICATION_FLAGS)DeviceNotifyWindowHandle);
        if (power.IsNull)
        {
            Log.RegistrationFailed(_log, "sleep and resume", Marshal.GetLastPInvokeError());
        }
        _ready.TrySetResult();

        while (PInvoke.GetMessage(&message, HWND.Null, 0, 0) > 0)
        {
            PInvoke.DispatchMessage(&message);
        }

        if (!power.IsNull)
        {
            PInvoke.UnregisterSuspendResumeNotification(power);
        }
        PInvoke.WTSUnRegisterSessionNotification(_window);
        PInvoke.DestroyWindow(_window);
    }

    private void RegisterForSessionChanges()
    {
        if (PInvoke.WTSRegisterSessionNotification(_window, NotifyForThisSession))
        {
            if (_registerRetries > 0)
            {
                PInvoke.KillTimer(_window, RegisterRetryTimer);
            }
            return;
        }
        var error = Marshal.GetLastPInvokeError();
        if (error == RpcInvalidBinding && _registerRetries++ < RegisterRetryLimit)
        {
            if (_registerRetries == 1)
            {
                PInvoke.SetTimer(_window, RegisterRetryTimer, RegisterRetryMilliseconds, null);
            }
            return;
        }
        PInvoke.KillTimer(_window, RegisterRetryTimer);
        Log.RegistrationFailed(_log, "session lock", error);
    }

    private static HWND CreateWindow()
    {
        fixed (char* className = WindowClassName)
        {
            var windowClass = new WNDCLASSEXW
            {
                cbSize = (uint)sizeof(WNDCLASSEXW),
                lpfnWndProc = &WindowProc,
                lpszClassName = className,
            };
            PInvoke.RegisterClassEx(&windowClass); // a second registration fails harmlessly
            return PInvoke.CreateWindowEx(0, className, null, 0, 0, 0, 0, 0,
                HWND.HWND_MESSAGE, HMENU.Null, HINSTANCE.Null, null);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A window procedure must never let an exception unwind into Windows.")]
    private static LRESULT WindowProc(HWND window, uint message, WPARAM wParam, LPARAM lParam)
    {
        if (s_current is { } watcher && watcher._window == window && message == TimerMessage && wParam.Value == RegisterRetryTimer)
        {
            watcher.RegisterForSessionChanges();
            return new LRESULT(0);
        }
        if (s_current is { } current && current._window == window && message is WtsSessionChange or PowerBroadcast)
        {
            try
            {
                current.Raise(message, wParam.Value);
            }
            catch (Exception e)
            {
                Log.HandlerFailed(current._log, e);
            }
            // TRUE grants a PBT query; the rest ignore the result.
            return new LRESULT(1);
        }
        return PInvoke.DefWindowProc(window, message, wParam, lParam);
    }

    private void Raise(uint message, nuint kind)
    {
        var handler = (message, kind) switch
        {
            (WtsSessionChange, WtsSessionLock) => Locked,
            (WtsSessionChange, WtsSessionUnlock) => Unlocked,
            (PowerBroadcast, PbtApmSuspend) => Suspending,
            (PowerBroadcast, PbtApmResumeSuspend or PbtApmResumeAutomatic) => Resumed,
            _ => null,
        };
        handler?.Invoke(this, EventArgs.Empty);
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Warning,
            Message = "Could not register for {What} notifications (Win32 error {Error}); the keyboard hook's periodic refresh still repairs a missed key-up")]
        public static partial void RegistrationFailed(ILogger logger, string what, int error);

        [LoggerMessage(Level = LogLevel.Error, Message = "A workstation event handler failed")]
        public static partial void HandlerFailed(ILogger logger, Exception exception);
    }
}
