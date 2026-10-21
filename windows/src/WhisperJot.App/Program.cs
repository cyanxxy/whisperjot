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

using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>
/// The entry point (DISABLE_XAML_GENERATED_MAIN). A second launch (Start menu,
/// a whisperjot:// link) is handed to the running instance before any XAML
/// starts, so it costs nothing and never installs a second keyboard hook.
/// </summary>
internal static class Program
{
    /// <summary>The single-instance key every launch registers under.</summary>
    internal const string InstanceKey = "main";

    [STAThread]
    private static int Main()
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        var main = AppInstance.FindOrRegisterForKey(InstanceKey);
        if (!main.IsCurrent)
        {
            var activation = AppInstance.GetCurrent().GetActivatedEventArgs();
            InstanceRedirect.AllowForeground(main.ProcessId);
            InstanceRedirect.WaitPumpingCom(Task.Run(() => main.RedirectActivationToAsync(activation).AsTask()));
            return 0;
        }
        Application.Start(callbackParams =>
        {
            SynchronizationContext.SetSynchronizationContext(
                new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            _ = new App(main);
        });
        return 0;
    }
}
