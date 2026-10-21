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
using Windows.Win32.System.Com;

namespace WhisperJot.Platform.Windows;

/// <summary>
/// The Win32 half of handing a second launch to the running instance, before
/// XAML starts (Windows App SDK "Create a single-instanced WinUI 3 app",
/// learn.microsoft.com, as of 2026-10-21).
/// </summary>
public static class InstanceRedirect
{
    /// <summary>
    /// Lets the running instance bring its window forward. This process may:
    /// the user just launched it. The running one, a tray app, may not by itself.
    /// </summary>
    public static void AllowForeground(uint processId) => PInvoke.AllowSetForegroundWindow(processId);

    /// <summary>
    /// Waits for <paramref name="task"/> on this STA thread while still
    /// dispatching COM calls, which the redirect needs; a plain blocking wait
    /// could deadlock it.
    /// </summary>
    public static void WaitPumpingCom(Task task)
    {
        ArgumentNullException.ThrowIfNull(task);
        using var done = new ManualResetEvent(initialState: false);
        _ = task.ContinueWith(_ => done.Set(), CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        var handle = (HANDLE)done.SafeWaitHandle.DangerousGetHandle();
        PInvoke.CoWaitForMultipleObjects((uint)CWMO_FLAGS.CWMO_DEFAULT, PInvoke.INFINITE, [handle], out _).ThrowOnFailure();
        task.GetAwaiter().GetResult();
    }
}
