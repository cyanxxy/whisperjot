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

    private static readonly VIRTUAL_KEY[] ChordModifiers =
    [
        VIRTUAL_KEY.VK_LCONTROL, VIRTUAL_KEY.VK_RCONTROL,
        VIRTUAL_KEY.VK_LMENU, VIRTUAL_KEY.VK_RMENU,
        VIRTUAL_KEY.VK_LWIN, VIRTUAL_KEY.VK_RWIN,
    ];

    /// <summary>The hook callback is static (unmanaged callers can't capture), so it finds its owner here. One hook per process.</summary>
    private static KeyboardHook? s_current;

    private readonly ConcurrentQueue<Action> _commands = new();
    private readonly TaskCompletionSource _installed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Action<HotkeyIntent> _onIntent;
    private readonly TimeProvider _time;
    private readonly ILogger _log;
    private readonly long _epoch;
    private readonly HotkeyRouter _router;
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
    /// Receives each intent on the hook thread. It must return at once: post the
    /// intent to the coordinator's thread and come back.
    /// </param>
    /// <param name="time">Monotonic time for the grammar and its timers.</param>
    /// <param name="logger">Diagnostics.</param>
    public KeyboardHook(HotkeyKey key, Action<HotkeyIntent> onIntent, TimeProvider time, ILogger logger)
    {
        _router = new HotkeyRouter(key);
        _onIntent = onIntent;
        _time = time;
        _log = logger;
        _epoch = time.GetTimestamp();
        _thread = new Thread(Run) { IsBackground = true, Name = "WhisperJot keyboard hook" };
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
    public void SetKey(HotkeyKey key) => Post(() => Emit(_router.SetKey(key, Now)));

    /// <summary>Turns the opt-in double-tap lock on or off.</summary>
    public void SetDoubleTapLock(bool enabled) => Post(() => _router.DoubleTapLockEnabled = enabled);

    /// <summary>Tells the hook a session it cannot see is in flight, so Esc still cancels it.</summary>
    public void SetExternalSessionActive(bool active) => Post(() => _router.ExternalSessionActive = active);

    /// <summary>The coordinator refused the begin (see <see cref="HotkeySessionSync.ShouldResetGrammar"/>).</summary>
    public void ResetGrammar() => Post(_router.ResetGrammar);

    /// <summary>The coordinator stopped capturing by other means (see <see cref="HotkeySessionSync.ShouldEndGrammarSession"/>).</summary>
    public void SessionEnded() => Post(() => Emit(_router.SessionEnded()));

    /// <summary>Reinstalls the hook now: call after resume from sleep or a session unlock.</summary>
    public void Refresh()
    {
        if (_threadId != 0)
        {
            PInvoke.PostThreadMessage(_threadId, RefreshMessage, default, default);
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
                Reinstall();
            }
            // Every pass, not only on a wake: a wake lost to a full queue must
            // not strand a command until the next one.
            DrainCommands();
        }
        PInvoke.UnhookWindowsHookEx(_hook);
        _hook = HHOOK.Null;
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
    private void Reinstall()
    {
        var old = _hook;
        if (!Install())
        {
            _hook = old;
            Log.ReinstallFailed(_log, Marshal.GetLastPInvokeError());
            return;
        }
        PInvoke.UnhookWindowsHookEx(old);
        _router.ForgetReleasedKeys(key => IsPhysicallyDown((VIRTUAL_KEY)key));
        Emit(_router.Resync(IsPhysicallyDown(VirtualKeyFor(_router.Key)), Now));
    }

    private void DrainCommands()
    {
        while (_commands.TryDequeue(out var command))
        {
            command();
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
        var stroke = new KeyStroke(Classify(key), (int)key, OtherModifiersDown(key));
        var wasHotkeyDown = _router.KeyIsDown;
        var decision = isDown ? _router.KeyDown(stroke, Now) : _router.KeyUp(stroke, Now);
        Emit(decision.Effects);

        // Right Alt released on its own would activate the focused app's menu
        // bar. Swallow the release and replay it behind an unassigned key, the
        // standard menu mask.
        if (!isDown && wasHotkeyDown && stroke.Class == KeyClass.Hotkey && _router.Key == HotkeyKey.RightAlt)
        {
            return SyntheticInput.Send(
            [
                SyntheticInput.Key(SyntheticInput.MenuMaskKey, up: false),
                SyntheticInput.Key(SyntheticInput.MenuMaskKey, up: true),
                SyntheticInput.Key(VIRTUAL_KEY.VK_RMENU, up: true, extended: true),
            ]);
        }
        return decision.Consume;
    }

    private KeyClass Classify(VIRTUAL_KEY key)
    {
        if (key == VirtualKeyFor(_router.Key))
        {
            return KeyClass.Hotkey;
        }
        return key switch
        {
            VIRTUAL_KEY.VK_SPACE => KeyClass.Space,
            VIRTUAL_KEY.VK_ESCAPE => KeyClass.Escape,
            VIRTUAL_KEY.VK_LSHIFT or VIRTUAL_KEY.VK_RSHIFT or VIRTUAL_KEY.VK_SHIFT
                or VIRTUAL_KEY.VK_LCONTROL or VIRTUAL_KEY.VK_RCONTROL or VIRTUAL_KEY.VK_CONTROL
                or VIRTUAL_KEY.VK_LMENU or VIRTUAL_KEY.VK_RMENU or VIRTUAL_KEY.VK_MENU
                or VIRTUAL_KEY.VK_LWIN or VIRTUAL_KEY.VK_RWIN or VIRTUAL_KEY.VK_CAPITAL => KeyClass.Modifier,
            _ => KeyClass.Other,
        };
    }

    /// <summary>Ctrl, Alt or Win held other than the dictation key itself.</summary>
    private bool OtherModifiersDown(VIRTUAL_KEY current)
    {
        var hotkey = VirtualKeyFor(_router.Key);
        foreach (var modifier in ChordModifiers)
        {
            // On AltGr layouts the driver sends a phantom Left Ctrl with every
            // Right Alt; it is part of the dictation key, not a chord.
            if (modifier == VIRTUAL_KEY.VK_LCONTROL && _altGrControlDown)
            {
                continue;
            }
            if (modifier != hotkey && modifier != current && IsPhysicallyDown(modifier))
            {
                return true;
            }
        }
        return false;
    }

    private static bool IsPhysicallyDown(VIRTUAL_KEY key) => PInvoke.GetAsyncKeyState((int)key) < 0;

    private static VIRTUAL_KEY VirtualKeyFor(HotkeyKey key) => key switch
    {
        HotkeyKey.RightControl => VIRTUAL_KEY.VK_RCONTROL,
        HotkeyKey.RightAlt => VIRTUAL_KEY.VK_RMENU,
        _ => throw new ArgumentOutOfRangeException(nameof(key), key, "Unknown hotkey."),
    };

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
                        Emit(_router.DoubleTapTimeout(Now));
                    }
                }),
                null, delay, Timeout.InfiniteTimeSpan);
        }
        if (effects.Intent is HotkeyIntent intent)
        {
            _onIntent(intent);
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

        [LoggerMessage(Level = LogLevel.Warning, Message = "Reinstalling the keyboard hook failed (Win32 error {Error}); keeping the current one")]
        public static partial void ReinstallFailed(ILogger logger, int error);
    }
}
