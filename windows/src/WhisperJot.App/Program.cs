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
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using WhisperJot.Core.Identity;
using WhisperJot.Platform.Windows;

// Windows App SDK 2.7 includes its WinRT initializer in this assembly.
// SafeDirectories includes the bundled runtime beside the executable
// without searching the working directory (.NET 10 CA5392, 2026-12-27).
[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.SafeDirectories)]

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
    private static int Main(string[] args)
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        if (TryHandleProtocolArgs(args, out var exitCode))
        {
            return exitCode;
        }
        // Subscribe before publishing the key. Redirects can arrive before
        // XAML even owns a dispatcher (AppInstance.Activated, Microsoft
        // Learn single-instance WinUI guide, 2026-12-30).
        var current = AppInstance.GetCurrent();
        var redirects = new ActivationQueue();
        current.Activated += (_, activation) => redirects.Receive(activation);
        var main = AppInstance.FindOrRegisterForKey(InstanceKey);
        if (!main.IsCurrent)
        {
            var activation = current.GetActivatedEventArgs();
            InstanceRedirect.AllowForeground(main.ProcessId);
            InstanceRedirect.WaitPumpingCom(Task.Run(() => main.RedirectActivationToAsync(activation).AsTask()));
            return 0;
        }
        Application.Start(callbackParams =>
        {
            SynchronizationContext.SetSynchronizationContext(
                new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            _ = new App(main, redirects);
        });
        return 0;
    }

    /// <summary>
    /// Registers the custom URL scheme for an unpackaged install (the Inno Setup
    /// .exe). Packaged (MSIX) builds declare it in Package.appxmanifest instead;
    /// calling RegisterForProtocolActivation in a packaged process throws
    /// E_ILLEGAL_METHOD_CALL (Windows App SDK ActivationRegistrationManager docs,
    /// read 2026-12-01).
    /// </summary>
    internal static void RegisterUnpackagedProtocol(AppIdentity identity)
    {
        if (AppFolders.IsPackaged || Environment.ProcessPath is not { Length: > 0 } exePath)
        {
            return;
        }
        ActivationRegistrationManager.RegisterForProtocolActivation(
            identity.UrlScheme,
            $"{exePath},0",
            identity.DisplayName,
            exePath);
    }

    /// <summary>What Windows App SDK protocol registration can throw when policy or registry blocks it.</summary>
    internal static bool IsProtocolRegistrationFailure(Exception e) =>
        e is COMException or UnauthorizedAccessException or InvalidOperationException;

    private static bool TryHandleProtocolArgs(string[] args, out int exitCode)
    {
        exitCode = 0;
        if (args.Length != 1)
        {
            return false;
        }
        if (string.Equals(args[0], "--register-protocol", StringComparison.Ordinal))
        {
            try
            {
                RegisterUnpackagedProtocol(WhisperJotServices.LoadIdentity());
            }
            catch (Exception e) when (IsProtocolRegistrationFailure(e))
            {
                exitCode = 1;
            }
            return true;
        }
        if (string.Equals(args[0], "--unregister-protocol", StringComparison.Ordinal))
        {
            if (!AppFolders.IsPackaged)
            {
                try
                {
                    var identity = WhisperJotServices.LoadIdentity();
                    ActivationRegistrationManager.UnregisterForProtocolActivation(
                        identity.UrlScheme,
                        Environment.ProcessPath ?? string.Empty);
                }
                catch (Exception e) when (IsProtocolRegistrationFailure(e))
                {
                    exitCode = 1;
                }
            }
            return true;
        }
        return false;
    }
}

/// <summary>Background callbacks append. Only the UI thread drains, after the initial link.</summary>
internal sealed class ActivationQueue
{
    private readonly ConcurrentQueue<AppActivationArguments> _pending = new();
    private Action? _notify;

    internal void Receive(AppActivationArguments activation)
    {
        _pending.Enqueue(activation);
        Volatile.Read(ref _notify)?.Invoke();
    }

    internal void Start(DispatcherQueue queue, Action<AppActivationArguments> open)
    {
        void Drain()
        {
            while (_pending.TryDequeue(out var activation))
            {
                open(activation);
            }
        }
        // Publish the wakeup before checking the queue. An overlapping
        // arrival may schedule an extra drain, never a second delivery.
        Interlocked.Exchange(ref _notify, () => queue.TryEnqueue(Drain));
        Drain();
    }
}
