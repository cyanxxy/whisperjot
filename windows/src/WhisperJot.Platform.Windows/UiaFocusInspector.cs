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
/// Asks UI Automation which element has keyboard focus: whose process it
/// belongs to, and whether it is a password field.
/// </summary>
/// <remarks>
/// UI Automation calls are cross-process and a hung target can block one for
/// a long time, so they run on a worker thread under a deadline: a target that
/// cannot answer in time is "unknown", and the ladder falls back to the clipboard
/// instead of freezing the app.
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
        var inspection = Task.Run(() => Inspect(context), CancellationToken.None);
        try
        {
            return await inspection.WaitAsync(Deadline, cancellationToken);
        }
        catch (TimeoutException)
        {
            Log.TimedOut(_log);
            return FocusVerdict.Unknown;
        }
    }

    /// <summary>Whether a password field has focus: the key-down check that stops a session (F18).</summary>
    public async Task<bool> IsPasswordFieldFocusedAsync(DictationContext context, CancellationToken cancellationToken) =>
        await InspectAsync(context, cancellationToken) == FocusVerdict.SecureField;

    [System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1031:Do not catch general exception types",
        Justification = "UI Automation crosses into other processes; any failure means the focus is unknown, and insertion falls back safely.")]
    private FocusVerdict Inspect(DictationContext context)
    {
        var com = PInvoke.CoInitializeEx(COINIT.COINIT_MULTITHREADED);
        IUIAutomation? automation = null;
        IUIAutomationElement? focused = null;
        try
        {
            automation = CUIAutomation8.CreateInstance<IUIAutomation>();
            focused = automation.GetFocusedElement();
            if (focused is null)
            {
                return FocusVerdict.Unknown; // nothing has focus (the desktop)
            }
            if (focused.get_CurrentIsPassword())
            {
                return FocusVerdict.SecureField;
            }
            if (context.TargetProcessId is not int target)
            {
                return FocusVerdict.Unknown;
            }
            var owner = focused.get_CurrentProcessId();
            if (owner == target)
            {
                return FocusVerdict.InTarget;
            }
            // A Store app's window belongs to ApplicationFrameHost, while its
            // content (and so the focused element) belongs to the app's own process.
            return context.TargetProcessName == "applicationframehost" ? FocusVerdict.InTarget : FocusVerdict.Elsewhere;
        }
        catch (Exception e)
        {
            // The element vanished mid-query, or an elevated window refused us
            // (COM source generators raise E_ACCESSDENIED as UnauthorizedAccessException).
            Log.QueryFailed(_log, e.HResult);
            return FocusVerdict.Unknown;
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
        [LoggerMessage(Level = LogLevel.Information, Message = "The focused app did not answer UI Automation in time")]
        public static partial void TimedOut(ILogger logger);

        [LoggerMessage(Level = LogLevel.Information, Message = "UI Automation focus query failed (HRESULT {HResult:X8})")]
        public static partial void QueryFailed(ILogger logger, int hResult);
    }
}
