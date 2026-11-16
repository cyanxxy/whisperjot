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

using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Threading;
using Windows.Win32.UI.Input.KeyboardAndMouse;
using Windows.Win32.UI.WindowsAndMessaging;
using WhisperJot.Core.Hotkey;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// The system-wide keyboard hook: the Windows counterpart of the macOS event
/// tap. It owns a dedicated thread with a message loop, because Windows calls a
/// low-level hook on the thread that installed it, and only while that thread
/// pumps messages.
/// </summary>
/// <remarks>
/// <para>
/// The hook callback must answer fast: past <c>LowLevelHooksTimeout</c> (at most
/// one second) Windows removes the hook silently, with no notification. So the
/// callback only classifies the key, asks the pure <see cref="HotkeyRouter"/>,
/// and posts the resulting intent; everything else happens elsewhere. Because
/// removal is silent, the hook is also reinstalled periodically and on demand
/// (after resume or unlock), resyncing the grammar with the key's real state.
/// </para>
/// <para>
/// All router access happens on the hook thread. Other threads reach it by
/// queuing a command and waking the loop with a thread message.
/// </para>
/// </remarks>
public sealed partial class KeyboardHook : IDisposable
{
    private const uint WakeMessage = PInvoke.WM_APP + 1;
    private const uint RefreshMessage = PInvoke.WM_APP + 2;

    /// <summary>Reinstalling is cheap and invisible, and it repairs a hook Windows dropped without telling us.</summary>
    private static readonly TimeSpan RefreshInterval = TimeSpan.FromSeconds(30);

    /// <summary>The hook callback is static (unmanaged callers can't capture), so it finds its owner here. One hook per process.</summary>
    private static KeyboardHook? s_current;

    private readonly ConcurrentQueue<Action> _commands = new();
    private readonly TaskCompletionSource _installed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Action<HotkeyIntent, int> _onIntent;
    private readonly TimeProvider _time;
    private readonly ILogger _log;
    private readonly long _epoch;
    private readonly HotkeyKeyboard _keyboard;
    private readonly Thread _thread;

    /// <summary>The scan code of the Left Ctrl that AltGr keyboard layouts synthesize alongside Right Alt.</summary>
    private const uint AltGrControlScanCode = 0x21D;

    private HHOOK _hook;
    private bool _altGrControlDown;
    /// <summary>Written once by the hook thread, read by any thread that posts a command.</summary>
    private volatile uint _threadId;
    private ITimer? _doubleTapTimer;
    private ITimer? _refreshTimer;
    private int _doubleTapGeneration;
    private bool _disposed;

    /// <summary>Creates a hook for <paramref name="key"/>; call <see cref="StartAsync"/> to install it.</summary>
    /// <param name="key">The dictation key.</param>
    /// <param name="onIntent">
    /// Receives each intent and the press it belongs to, on the hook thread. It
    /// must return at once: post the intent to the coordinator's thread and come
    /// back. The press goes back with <see cref="ResetGrammar"/> and <see cref="SessionEnded"/>.
    /// </param>
    /// <param name="time">Monotonic time for the grammar and its timers.</param>
    /// <param name="logger">Diagnostics.</param>
    public KeyboardHook(HotkeyKey key, Action<HotkeyIntent, int> onIntent, TimeProvider time, ILogger logger)
    {
        _keyboard = new HotkeyKeyboard(key, IsDown);
        _onIntent = onIntent;
        _time = time;
        _log = logger;
        _epoch = time.GetTimestamp();
        // Above the app's other threads: every keystroke on the PC waits for this
        // one, and an answer later than a second gets the hook removed.
        _thread = new Thread(Run) { IsBackground = true, Name = "WhisperJot keyboard hook", Priority = ThreadPriority.Highest };
    }

    /// <summary>Starts the hook thread and completes once the hook is installed (or throws why it could not be).</summary>
    public Task StartAsync()
    {
        if (Interlocked.CompareExchange(ref s_current, this, null) is not null)
        {
            throw new InvalidOperationException("Only one keyboard hook may run per process.");
        }
        _thread.Start();
        return _installed.Task;
    }

    /// <summary>Changes the dictation key; a press of the old key in progress is ended (its words are kept).</summary>
    public void SetKey(HotkeyKey key) => Post(() => Emit(_keyboard.SetKey(key, Now)));

    /// <summary>Turns the opt-in double-tap lock on or off.</summary>
    public void SetDoubleTapLock(bool enabled) => Post(() => _keyboard.Router.DoubleTapLockEnabled = enabled);

    /// <summary>Tells the hook a session it cannot see is in flight, so Esc still cancels it.</summary>
    public void SetExternalSessionActive(bool active) => Post(() => _keyboard.Router.ExternalSessionActive = active);

    /// <summary>The coordinator refused <paramref name="press"/>'s begin (see <see cref="HotkeySessionSync.ShouldResetGrammar"/>).</summary>
    public void ResetGrammar(int press) => Post(() => _keyboard.Router.ResetGrammar(press));

    /// <summary>
    /// The coordinator stopped capturing <paramref name="press"/>'s session by
    /// other means (see <see cref="HotkeySessionSync.ShouldEndGrammarSession"/>).
    /// </summary>
    public void SessionEnded(int press) => Post(() => Emit(_keyboard.Router.SessionEnded(press)));

    /// <summary>
    /// Reinstalls the hook now: call on lock or sleep, and with
    /// <paramref name="afterAbsence"/> on unlock or resume, when no key can
    /// still be held and keys the hook swallowed are forgotten too.
    /// </summary>
    public void Refresh(bool afterAbsence = false)
    {
        if (_threadId != 0)
        {
            PInvoke.PostThreadMessage(_threadId, RefreshMessage, new WPARAM(afterAbsence ? 1u : 0u), default);
        }
    }

    /// <summary>Removes the hook and ends its thread.</summary>
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        if (_threadId != 0)
        {
            PInvoke.PostThreadMessage(_threadId, PInvoke.WM_QUIT, default, default);
            _thread.Join(TimeSpan.FromSeconds(2));
        }
        _doubleTapTimer?.Dispose();
        _refreshTimer?.Dispose();
        Interlocked.CompareExchange(ref s_current, null, this);
    }

    private TimeSpan Now => _time.GetElapsedTime(_epoch);

    private void Post(Action command)
    {
        _commands.Enqueue(command);
        if (_threadId != 0)
        {
            PInvoke.PostThreadMessage(_threadId, WakeMessage, default, default);
        }
    }

    private unsafe void Run()
    {
        // A thread has no message queue until it makes a User call, and
        // PostThreadMessage to a thread without one fails. Create it before
        // anyone can learn the id.
        MSG message;
        PInvoke.PeekMessage(&message, HWND.Null, PInvoke.WM_USER, PInvoke.WM_USER, PEEK_MESSAGE_REMOVE_TYPE.PM_NOREMOVE);
        _threadId = PInvoke.GetCurrentThreadId();
        OptOutOfPowerThrottling();
        if (!Install())
        {
            _installed.TrySetException(new Win32Exception(Marshal.GetLastPInvokeError(), "The keyboard hook could not be installed."));
            Interlocked.CompareExchange(ref s_current, null, this);
            return;
        }
        _installed.TrySetResult();
        _refreshTimer = _time.CreateTimer(
            _ => PInvoke.PostThreadMessage(_threadId, RefreshMessage, default, default),
            null, RefreshInterval, RefreshInterval);
        DrainCommands(); // anything queued before the thread id was known

        while (PInvoke.GetMessage(&message, HWND.Null, 0, 0) > 0)
        {
            if (message.message == RefreshMessage)
            {
                var afterAbsence = message.wParam.Value != 0;
                _commands.Enqueue(() => Reinstall(afterAbsence)); // run guarded, with the rest
            }
            // Every pass, not only on a wake: a wake lost to a full queue must
            // not strand a command until the next one.
            DrainCommands();
        }
        PInvoke.UnhookWindowsHookEx(_hook);
        _hook = HHOOK.Null;
    }

    /// <summary>
    /// Asks for full speed on this thread. A tray app has no visible window,
    /// and Windows gives such a process Low quality of service: on battery,
    /// "selects most efficient CPU frequency and schedules to efficient core"
    /// (Quality of Service, learn.microsoft.com, checked 2026-11-16). A hook
    /// answering from a slowed efficient core is the one Windows silently
    /// removes. Tagging the thread HighQoS (THREAD_POWER_THROTTLING_EXECUTION_SPEED
    /// controlled and off, SetThreadInformation, Windows 10 1709 and later) costs
    /// nothing while it waits in GetMessage, which is nearly always.
    /// </summary>
    private unsafe void OptOutOfPowerThrottling()
    {
        var state = new THREAD_POWER_THROTTLING_STATE
        {
            Version = PInvoke.THREAD_POWER_THROTTLING_CURRENT_VERSION,
            ControlMask = PInvoke.THREAD_POWER_THROTTLING_EXECUTION_SPEED,
            StateMask = 0,
        };
        if (!PInvoke.SetThreadInformation(PInvoke.GetCurrentThread(), THREAD_INFORMATION_CLASS.ThreadPowerThrottling,
                &state, (uint)sizeof(THREAD_POWER_THROTTLING_STATE)))
        {
            // Older Windows without the class: the hook still works, at the OS's pace.
            var error = Marshal.GetLastPInvokeError();
            Log.ThrottlingOptOutFailed(_log, error);
        }
    }

    private unsafe bool Install()
    {
        _hook = PInvoke.SetWindowsHookEx(WINDOWS_HOOK_ID.WH_KEYBOARD_LL, &HookProc, HINSTANCE.Null, 0);
        return !_hook.IsNull;
    }

    /// <summary>
    /// Installs a fresh hook before removing the old one, so no event falls in a
    /// gap, then repairs a release the grammar may have missed while a dropped
    /// hook was gone.
    /// </summary>
    private void Reinstall(bool afterAbsence)
    {
        var old = _hook;
        if (!Install())
        {
            _hook = old;
            Log.ReinstallFailed(_log, Marshal.GetLastPInvokeError());
            return;
        }
        PInvoke.UnhookWindowsHookEx(old);
        _keyboard.ForgetReleasedKeys(key => IsPhysicallyDown((VIRTUAL_KEY)key), afterAbsence);
        Emit(_keyboard.Resync(Now));
    }

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "The hook thread's loop: an exception escaping it would end the process and every keystroke's hook with it.")]
    private void DrainCommands()
    {
        while (_commands.TryDequeue(out var command))
        {
            try
            {
                command();
            }
            catch (Exception e)
            {
                Log.CommandFailed(_log, e);
            }
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "A low-level hook callback must never let an exception unwind into the OS; the key passes through.")]
    private static unsafe LRESULT HookProc(int code, WPARAM wParam, LPARAM lParam)
    {
        try
        {
            if (code >= 0 && s_current is { } hook && hook.Route((uint)wParam.Value, *(KBDLLHOOKSTRUCT*)lParam.Value))
            {
                return new LRESULT(1); // consumed: no app sees this key
            }
        }
        catch (Exception e)
        {
            // An exception must never escape into the OS; the keystroke passes untouched.
            if (s_current is { } hook)
            {
                Log.HookFailed(hook._log, e);
            }
        }
        return PInvoke.CallNextHookEx(HHOOK.Null, code, wParam, lParam);
    }

    /// <summary>Routes one event; returns whether to consume it.</summary>
    private bool Route(uint message, KBDLLHOOKSTRUCT info)
    {
        // Our own synthetic keystrokes (paste, typing, the menu mask) are not the user's.
        if (info.dwExtraInfo == SyntheticInput.Tag)
        {
            return false;
        }
        var key = (VIRTUAL_KEY)info.vkCode;
        var isDown = message is PInvoke.WM_KEYDOWN or PInvoke.WM_SYSKEYDOWN;
        if (key == VIRTUAL_KEY.VK_LCONTROL && info.scanCode == AltGrControlScanCode)
        {
            _altGrControlDown = isDown;
        }
        var physical = Classify(key, info.scanCode);
        var decision = isDown ? _keyboard.KeyDown(physical, (int)key, Now) : _keyboard.KeyUp(physical, (int)key, Now);
        Emit(decision.Effects);

        // An Alt released with nothing in between would activate the focused
        // app's menu bar. Swallow the release and replay it behind an unassigned
        // key, the standard menu mask.
        if (decision.MaskMenu)
        {
            return SyntheticInput.Send(
            [
                SyntheticInput.Key(SyntheticInput.MenuMaskKey, up: false),
                SyntheticInput.Key(SyntheticInput.MenuMaskKey, up: true),
                SyntheticInput.Key(key, up: true, extended: key == VIRTUAL_KEY.VK_RMENU),
            ]);
        }
        return decision.Consume;
    }

    private static PhysicalKey Classify(VIRTUAL_KEY key, uint scanCode) => key switch
    {
        // On AltGr layouts the driver sends a phantom Left Ctrl with every Right
        // Alt; it is part of Right Alt, never Left Ctrl.
        VIRTUAL_KEY.VK_LCONTROL when scanCode == AltGrControlScanCode => PhysicalKey.OtherModifier,
        VIRTUAL_KEY.VK_LCONTROL => PhysicalKey.LeftControl,
        VIRTUAL_KEY.VK_RCONTROL => PhysicalKey.RightControl,
        VIRTUAL_KEY.VK_LMENU => PhysicalKey.LeftAlt,
        VIRTUAL_KEY.VK_RMENU => PhysicalKey.RightAlt,
        VIRTUAL_KEY.VK_LWIN => PhysicalKey.LeftWin,
        VIRTUAL_KEY.VK_RWIN => PhysicalKey.RightWin,
        VIRTUAL_KEY.VK_SPACE => PhysicalKey.Space,
        VIRTUAL_KEY.VK_ESCAPE => PhysicalKey.Escape,
        VIRTUAL_KEY.VK_LSHIFT or VIRTUAL_KEY.VK_RSHIFT or VIRTUAL_KEY.VK_SHIFT
            or VIRTUAL_KEY.VK_CONTROL or VIRTUAL_KEY.VK_MENU or VIRTUAL_KEY.VK_CAPITAL => PhysicalKey.OtherModifier,
        _ => PhysicalKey.Other,
    };

    /// <summary>Whether <paramref name="key"/> is physically down, the AltGr phantom Ctrl excluded.</summary>
    private bool IsDown(PhysicalKey key) => key switch
    {
        PhysicalKey.LeftControl => !_altGrControlDown && IsPhysicallyDown(VIRTUAL_KEY.VK_LCONTROL),
        PhysicalKey.RightControl => IsPhysicallyDown(VIRTUAL_KEY.VK_RCONTROL),
        PhysicalKey.LeftAlt => IsPhysicallyDown(VIRTUAL_KEY.VK_LMENU),
        PhysicalKey.RightAlt => IsPhysicallyDown(VIRTUAL_KEY.VK_RMENU),
        PhysicalKey.LeftWin => IsPhysicallyDown(VIRTUAL_KEY.VK_LWIN),
        PhysicalKey.RightWin => IsPhysicallyDown(VIRTUAL_KEY.VK_RWIN),
        PhysicalKey.Space => IsPhysicallyDown(VIRTUAL_KEY.VK_SPACE),
        PhysicalKey.Escape => IsPhysicallyDown(VIRTUAL_KEY.VK_ESCAPE),
        _ => false,
    };

    private static bool IsPhysicallyDown(VIRTUAL_KEY key) => PInvoke.GetAsyncKeyState((int)key) < 0;

    /// <summary>Delivers an intent and runs the timer side effects. Hook thread only.</summary>
    private void Emit(HotkeyEffects effects)
    {
        if (effects.DisarmTimer)
        {
            DisarmDoubleTap();
        }
        if (effects.ArmTimer is TimeSpan delay)
        {
            DisarmDoubleTap();
            var generation = _doubleTapGeneration;
            _doubleTapTimer = _time.CreateTimer(
                _ => Post(() =>
                {
                    // A timer disarmed after it fired must not deliver a stale timeout.
                    if (generation == _doubleTapGeneration)
                    {
                        Emit(_keyboard.Router.DoubleTapTimeout(Now));
                    }
                }),
                null, delay, Timeout.InfiniteTimeSpan);
        }
        if (effects.Intent is HotkeyIntent intent)
        {
            _onIntent(intent, effects.Press);
        }
    }

    private void DisarmDoubleTap()
    {
        _doubleTapGeneration++;
        _doubleTapTimer?.Dispose();
        _doubleTapTimer = null;
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Error, Message = "The keyboard hook callback failed; the key passed through")]
        public static partial void HookFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "A keyboard hook command failed; the hook keeps running")]
        public static partial void CommandFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Information, Message = "The keyboard hook thread keeps the OS's power policy (Win32 error {Error})")]
        public static partial void ThrottlingOptOutFailed(ILogger logger, int error);

        [LoggerMessage(Level = LogLevel.Warning, Message = "Reinstalling the keyboard hook failed (Win32 error {Error}); keeping the current one")]
        public static partial void ReinstallFailed(ILogger logger, int error);
    }
}
