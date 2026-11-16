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

using System.Runtime.InteropServices.Marshalling;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.System.Com;
using Windows.Win32.UI.Accessibility;
using WhisperJot.Core.Insertion;
using WhisperJot.Core.Session;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// Where keyboard focus is: whose window takes the keys (asked of the window
/// manager), and whether the focused element is a password field (asked of
/// UI Automation).
/// </summary>
/// <remarks>
/// UI Automation is not asked who owns focus. Chromium and Electron apps
/// (Claude, VS Code, browsers) build their accessibility tree on the first
/// query, often past any sensible deadline, and WebView2 content answers from a
/// helper process; either read as "not the target" and every dictation fell
/// back to Ctrl+V. The window manager answers that instantly and is what
/// actually routes the keys. UI Automation calls are cross-process and a hung
/// target can block one, so the password check runs on a worker thread under a
/// deadline; when it cannot answer, the keys still provably go to the target,
/// and the text goes in, as on macOS when the focused element can't be read
/// but the focused app is the target.
/// </remarks>
public sealed partial class UiaFocusInspector : IFocusInspector
{
    private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(1.5);

    private readonly ILogger _log;

    /// <summary>Creates the inspector.</summary>
    public UiaFocusInspector(ILogger logger)
    {
        _log = logger;
    }

    /// <inheritdoc/>
    public async Task<FocusVerdict> InspectAsync(DictationContext context, CancellationToken cancellationToken)
    {
        var keys = ForegroundWindow.KeyboardFocus(context.TargetProcessId);
        if (keys != FocusVerdict.InTarget)
        {
            return keys;
        }
        var check = Task.Run(IsPasswordField, CancellationToken.None);
        try
        {
            return await check.WaitAsync(Deadline, cancellationToken) == true ? FocusVerdict.SecureField : FocusVerdict.InTarget;
        }
        catch (TimeoutException)
        {
            Log.TimedOut(_log);
            return FocusVerdict.InTarget;
        }
    }

    /// <summary>Whether a password field has focus: the key-down check that stops a session (F18).</summary>
    public async Task<bool> IsPasswordFieldFocusedAsync(DictationContext context, CancellationToken cancellationToken) =>
        await InspectAsync(context, cancellationToken) == FocusVerdict.SecureField;

    /// <summary>Whether the focused element is a password field, or null when UI Automation could not say.</summary>
    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "UI Automation crosses into other processes; any failure means the password state is unknown.")]
    private bool? IsPasswordField()
    {
        var com = PInvoke.CoInitializeEx(COINIT.COINIT_MULTITHREADED);
        IUIAutomation? automation = null;
        IUIAutomationElement? focused = null;
        try
        {
            automation = CUIAutomation8.CreateInstance<IUIAutomation>();
            // The caller stops waiting at the deadline, but this thread would
            // wait out UI Automation's own: 20 s per call by default
            // (IUIAutomation2::TransactionTimeout, learn.microsoft.com, checked
            // 2026-11-16). Every dictation into a hung app then parked another
            // pool thread, which delays the timers and network continuations
            // the next dictation needs. Same deadline here, so the thread comes back.
            if ((object)automation is IUIAutomation2 timeouts)
            {
                var milliseconds = (uint)Deadline.TotalMilliseconds;
                timeouts.put_ConnectionTimeout(milliseconds);
                timeouts.put_TransactionTimeout(milliseconds);
            }
            focused = automation.GetFocusedElement();
            return focused?.get_CurrentIsPassword();
        }
        catch (Exception e)
        {
            // The element vanished mid-query, or an elevated window refused us
            // (COM source generators raise E_ACCESSDENIED as UnauthorizedAccessException).
            Log.QueryFailed(_log, e.HResult);
            return null;
        }
        finally
        {
            // Released here, not by a GC that may run after this thread left COM.
            ((object?)focused as ComObject)?.FinalRelease();
            ((object?)automation as ComObject)?.FinalRelease();
            if (com.Succeeded)
            {
                PInvoke.CoUninitialize();
            }
        }
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "The focused app did not answer UI Automation in time; inserting without the password check")]
        public static partial void TimedOut(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "UI Automation focus query failed (HRESULT {HResult:X8})")]
        public static partial void QueryFailed(ILogger logger, int hResult);
    }
}
