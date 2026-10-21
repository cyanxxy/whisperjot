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

using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using WhisperJot.Core.Settings;
using WhisperJot.Platform.Windows;

namespace WhisperJot.App;

/// <summary>
/// The tray app: no main window. It builds the services on the UI thread
/// (which becomes the coordinator's owner, the counterpart of @MainActor),
/// shows the tray icon and the pill, and opens Settings or History on demand.
/// </summary>
public partial class App : Application
{
    private FileLoggerFactory? _loggers;
    private ILogger _log = NullLogger.Instance;
    private WhisperJotServices? _services;
    private TrayIcon? _tray;
    private PillWindow? _pill;
    private SettingsWindow? _settings;
    private HistoryWindow? _history;
    private bool _quitting;

    public App()
    {
        InitializeComponent();
        // A tray app outlives its windows: closing Settings must not end it.
        DispatcherShutdownMode = DispatcherShutdownMode.OnExplicitShutdown;
        UnhandledException += OnUnhandledException;
    }

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        // One instance: a second launch (Start menu, a whisperjot:// link) opens
        // Settings in the running one instead of starting a second hook.
        var instance = AppInstance.FindOrRegisterForKey("main");
        if (!instance.IsCurrent)
        {
            await instance.RedirectActivationToAsync(AppInstance.GetCurrent().GetActivatedEventArgs());
            Exit();
            return;
        }
        var queue = DispatcherQueue.GetForCurrentThread();
        instance.Activated += (_, _) => queue.TryEnqueue(ShowSettings);

        var identity = WhisperJotServices.LoadIdentity();
        try
        {
            _loggers = new FileLoggerFactory(AppFolders.DataRoot(identity));
            _log = _loggers.CreateLogger("App");
            var owner = SynchronizationContext.Current
                ?? throw new InvalidOperationException("The UI thread has no synchronization context.");
            _services = WhisperJotServices.Create(owner, _loggers);
            _pill = new PillWindow(_services);
            _tray = new TrayIcon(
                Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico"),
                identity.DisplayName,
                [
                    new TrayMenuItem("Settings…", ShowSettings),
                    new TrayMenuItem("History…", ShowHistory),
                    TrayMenuItem.Separator,
                    new TrayMenuItem($"Quit {identity.DisplayName}", Quit),
                ],
                ShowSettings,
                _loggers.CreateLogger<TrayIcon>());
            await _services.StartAsync();
            Log.Started(_log, _services.Layout.Root);
            if (!HasTranscriptionKey(_services))
            {
                ShowSettings(); // first run: nothing works without a key
            }
        }
        catch (Exception e)
        {
            Log.StartupFailed(_log, e);
            NativeDialog.ShowError(identity.DisplayName, $"{identity.DisplayName} could not start: {e.Message}");
            Exit();
        }
    }

    private static bool HasTranscriptionKey(WhisperJotServices services) =>
        services.Settings.Current.TranscriptionProvider.SecretAccount() is { } account && services.Secrets.Has(account);

    private void ShowSettings()
    {
        if (_services is null || _quitting)
        {
            return;
        }
        if (_settings is null)
        {
            _settings = new SettingsWindow(_services, _loggers!.LogFile);
            _settings.Closed += (_, _) => _settings = null;
        }
        _settings.Activate();
    }

    private void ShowHistory()
    {
        if (_services is null || _quitting)
        {
            return;
        }
        if (_history is null)
        {
            _history = new HistoryWindow(_services);
            _history.Closed += (_, _) => _history = null;
        }
        _history.Activate();
    }

    private async void Quit()
    {
        if (_quitting)
        {
            return;
        }
        _quitting = true;
        try
        {
            _settings?.Close();
            _history?.Close();
            _tray?.Dispose();
            if (_services is not null)
            {
                // Waits for a recording in progress to reach the disk.
                await _services.DisposeAsync();
            }
            _pill?.Close();
        }
        catch (Exception e)
        {
            Log.QuitFailed(_log, e);
        }
        finally
        {
            _loggers?.Dispose();
            Exit();
        }
    }

    private void OnUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        // Logged and survived: a UI bug must not take a recording down with it.
        Log.Unhandled(_log, e.Exception);
        e.Handled = true;
    }

    private static partial class Log
    {
        [LoggerMessage(Level = LogLevel.Information, Message = "Started; data in {Root}")]
        public static partial void Started(ILogger logger, string root);

        [LoggerMessage(Level = LogLevel.Critical, Message = "Startup failed")]
        public static partial void StartupFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "Quitting cleanly failed")]
        public static partial void QuitFailed(ILogger logger, Exception exception);

        [LoggerMessage(Level = LogLevel.Error, Message = "Unhandled UI exception")]
        public static partial void Unhandled(ILogger logger, Exception exception);
    }
}
